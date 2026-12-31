import AppKit
import ApplicationServices
import Carbon

@MainActor
struct MacTextOutput: TextOutput {
    private struct Destination: DictationDestination {
        let pid: pid_t
        let field: AXUIElement
        let window: AXUIElement?
        let identifier: String?
        let role: String
    }

    func currentDestination() -> (any DictationDestination)? {
        focusedDestination()
    }

    func deliver(_ transcript: String, to destination: (any DictationDestination)?) throws -> OutputResult {
        guard let target = destination as? Destination, let current = matchingFocus(target) else {
            return .copyAvailable
        }
        let text = Self.separate(transcript, after: lastCharacterAtEndCaret(of: current.field))
        try copy(text)

        if let item = pasteMenuItem(for: target.pid) {
            guard matchingFocus(target) != nil else { return .copyAvailable }
            let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
            if result == .success { return .pasteRequested }
            if result == .cannotComplete { return .copyAvailable }
        }

        guard let field = matchingFocus(target)?.field else { return .copyAvailable }
        var settable = DarwinBoolean(false)
        let selectedText = kAXSelectedTextAttribute as CFString
        if AXUIElementIsAttributeSettable(field, selectedText, &settable) == .success, settable.boolValue {
            let result = AXUIElementSetAttributeValue(field, selectedText, text as CFString)
            if result == .success { return .pasteRequested }
            if result == .cannotComplete { return .copyAvailable }
        }

        guard CGPreflightPostEventAccess(),
              let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false),
              matchingFocus(target) != nil
        else { return .copyAvailable }

        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return .pasteRequested
    }

    func copy(_ text: String) throws {
        let pasteboard = NSPasteboard.general
        pasteboard.prepareForNewContents(with: .currentHostOnly)
        guard pasteboard.setString(text, forType: .string) else {
            throw OutputError.clipboardUnavailable
        }
    }

    nonisolated static func separate(_ text: String, after preceding: Character?) -> String {
        guard let preceding, let first = text.first,
              preceding.isLetter || preceding.isNumber || ".!?…।॥،,:;。！？)]}”’".contains(preceding),
              first.isLetter || first.isNumber || "\"“‘(".contains(first)
        else { return text }
        return " " + text
    }

    private func lastCharacterAtEndCaret(of field: AXUIElement) -> Character? {
        guard let selection = attribute(kAXSelectedTextRangeAttribute, of: field),
              CFGetTypeID(selection) == AXValueGetTypeID()
        else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(selection as! AXValue, .cfRange, &range),
              range.length == 0, range.location > 0
        else { return nil }

        if let value = attribute(kAXValueAttribute, of: field) as? String,
           value.utf16.count == range.location {
            return value.last
        }
        guard (attribute(kAXNumberOfCharactersAttribute, of: field) as? Int) == range.location else {
            return nil
        }
        var previous = CFRange(location: range.location - 1, length: 1)
        guard let argument = AXValueCreate(.cfRange, &previous) else { return nil }
        var result: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            field, kAXStringForRangeParameterizedAttribute as CFString, argument, &result
        ) == .success else { return nil }
        return (result as? String)?.last
    }

    private func matchingFocus(_ target: Destination) -> Destination? {
        guard let current = focusedDestination(), target.pid == current.pid else { return nil }
        if CFEqual(target.field, current.field) { return current }
        guard let identifier = target.identifier, identifier == current.identifier,
              let window = target.window, let currentWindow = current.window, CFEqual(window, currentWindow),
              target.role == current.role
        else { return nil }
        return current
    }

    private func pasteMenuItem(for pid: pid_t) -> AXUIElement? {
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.1)
        guard let menuBar = element(kAXMenuBarAttribute, of: application) else { return nil }
        for entry in children(of: menuBar) {
            for menu in children(of: entry) {
                guard let candidate = children(of: menu).first(where: { item in
                    (attribute(kAXRoleAttribute, of: item) as? String) == kAXMenuItemRole &&
                    (attribute(kAXMenuItemCmdCharAttribute, of: item) as? String)?.lowercased() == "v" &&
                    (attribute(kAXMenuItemCmdModifiersAttribute, of: item) as? Int) == 0 &&
                    (attribute(kAXEnabledAttribute, of: item) as? Bool) == true
                }) else { continue }
                return candidate
            }
        }
        return nil
    }

    private func children(of element: AXUIElement) -> [AXUIElement] {
        attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? []
    }

    private func focusedDestination() -> Destination? {
        guard AXIsProcessTrusted(),
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              pid != ProcessInfo.processInfo.processIdentifier
        else { return nil }

        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.1)
        let field: AXUIElement
        if let focused = element(kAXFocusedUIElementAttribute, of: application) {
            field = focused
        } else {
            guard let focused = element(kAXFocusedUIElementAttribute, of: AXUIElementCreateSystemWide()) else {
                return nil
            }
            var fieldPID: pid_t = 0
            guard AXUIElementGetPid(focused, &fieldPID) == .success, fieldPID == pid else { return nil }
            field = focused
        }
        AXUIElementSetMessagingTimeout(field, 0.1)
        guard let role = attribute(kAXRoleAttribute, of: field) as? String,
              (attribute(kAXSubroleAttribute, of: field) as? String) != kAXSecureTextFieldSubrole
        else { return nil }

        var editable = DarwinBoolean(false)
        let canSetText = AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &editable)
        let textRoles = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
        guard textRoles.contains(role) || (canSetText == .success && editable.boolValue) else { return nil }
        let identifier = [kAXIdentifierAttribute, "AXDOMIdentifier"].lazy
            .compactMap { attribute($0, of: field) as? String }
            .first { !$0.isEmpty }
        let window = element(kAXFocusedWindowAttribute, of: application)
        return Destination(pid: pid, field: field, window: window, identifier: identifier, role: role)
    }

    private func element(_ name: String, of parent: AXUIElement) -> AXUIElement? {
        guard let value = attribute(name, of: parent), CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    private func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    private enum OutputError: LocalizedError {
        case clipboardUnavailable
        var errorDescription: String? { "Could not write to the local clipboard." }
    }
}
