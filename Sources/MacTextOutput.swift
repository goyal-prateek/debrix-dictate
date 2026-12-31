import AppKit
import ApplicationServices
import Carbon

@MainActor
final class MacTextOutput: TextOutput {
    private struct Destination {
        let pid: pid_t
        let field: AXUIElement
        let window: AXUIElement?
        let identifier: String?
        let role: String
    }

    private enum PasteAttempt {
        case requested, focusChanged, copied
    }

    private struct PendingPaste {
        let transcript: String
        let clipboardChange: Int
        let complete: @MainActor (Bool) -> Void
    }

    private var pending: PendingPaste?
    private var inputMonitor: Any?
    private var clickTask: Task<Void, Never>?
    private var expiration: Task<Void, Never>?

    func deliver(_ transcript: String, onDeferredPaste: @escaping @MainActor (Bool) -> Void) throws -> OutputResult {
        cancelPendingPaste()
        if let target = focusedDestination() {
            switch try paste(transcript, into: target) {
            case .requested: return .pasteRequested
            case .copied: return .copied
            case .focusChanged: break
            }
        }
        try copy(transcript)
        guard AXIsProcessTrusted() else { return .copied }

        let clipboardChange = NSPasteboard.general.changeCount
        guard let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseUp, .keyDown], handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handleInput(event) }
        }) else { return .copied }

        inputMonitor = monitor
        pending = PendingPaste(transcript: transcript, clipboardChange: clipboardChange, complete: onDeferredPaste)
        expiration = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            self?.finishPendingPaste(pasted: false)
        }
        return .awaitingTextField
    }

    func cancelPendingPaste() {
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        inputMonitor = nil
        pending = nil
        clickTask?.cancel()
        clickTask = nil
        expiration?.cancel()
        expiration = nil
    }

    isolated deinit { cancelPendingPaste() }

    private func finishPendingPaste(pasted: Bool) {
        let complete = pending?.complete
        cancelPendingPaste()
        complete?(pasted)
    }

    private func handleInput(_ event: NSEvent) {
        guard let pending else { return }
        if NSPasteboard.general.changeCount != pending.clipboardChange
            || (event.type == .keyDown && event.keyCode == UInt16(kVK_ANSI_V) && event.modifierFlags.contains(.command)) {
            finishPendingPaste(pasted: false)
            return
        }
        guard event.type == .leftMouseUp, event.modifierFlags.intersection([.command, .control]).isEmpty else { return }
        let location = NSEvent.mouseLocation
        let point = event.cgEvent?.location
            ?? CGPoint(x: location.x, y: CGDisplayBounds(CGMainDisplayID()).height - location.y)

        clickTask?.cancel()
        clickTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            self?.pasteAfterClick(at: point)
        }
    }

    private func pasteAfterClick(at point: CGPoint) {
        guard let pending else { return }
        guard NSPasteboard.general.changeCount == pending.clipboardChange else {
            finishPendingPaste(pasted: false)
            return
        }
        guard let target = focusedDestination(), clicked(point, in: target),
              NSPasteboard.general.changeCount == pending.clipboardChange
        else { return }

        let result = try? paste(pending.transcript, into: target)
        finishPendingPaste(pasted: result == .requested)
    }

    private func clicked(_ point: CGPoint, in target: Destination) -> Bool {
        let system = AXUIElementCreateSystemWide()
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success
        else { return false }

        for _ in 0..<16 {
            guard let candidate = hit else { break }
            if CFEqual(candidate, target.field) { return true }
            hit = element(kAXParentAttribute, of: candidate)
        }
        return false
    }

    private func paste(_ transcript: String, into target: Destination) throws -> PasteAttempt {
        guard let current = matchingFocus(target) else { return .focusChanged }
        let text = Self.separate(transcript, after: lastCharacterAtEndCaret(of: current.field))
        try copy(text)
        let clipboardChange = NSPasteboard.general.changeCount

        if let item = pasteMenuItem(for: target.pid) {
            guard matchingFocus(target) != nil else { return .focusChanged }
            guard NSPasteboard.general.changeCount == clipboardChange else { return .copied }
            let result = AXUIElementPerformAction(item, kAXPressAction as CFString)
            if result == .success { return .requested }
            if result == .cannotComplete { return .copied }
        }

        guard let field = matchingFocus(target)?.field else { return .focusChanged }
        guard NSPasteboard.general.changeCount == clipboardChange else { return .copied }
        var settable = DarwinBoolean(false)
        let selectedText = kAXSelectedTextAttribute as CFString
        if AXUIElementIsAttributeSettable(field, selectedText, &settable) == .success, settable.boolValue {
            let result = AXUIElementSetAttributeValue(field, selectedText, text as CFString)
            if result == .success { return .requested }
            if result == .cannotComplete { return .copied }
        }

        guard CGPreflightPostEventAccess(),
              let source = CGEventSource(stateID: .combinedSessionState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else { return .copied }
        guard matchingFocus(target) != nil else { return .focusChanged }
        guard NSPasteboard.general.changeCount == clipboardChange else { return .copied }

        down.flags = .maskCommand
        up.flags = .maskCommand
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return .requested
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
              (attribute(kAXSubroleAttribute, of: field) as? String) != kAXSecureTextFieldSubrole,
              (attribute(kAXEnabledAttribute, of: field) as? Bool) != false,
              (attribute("AXEditable", of: field) as? Bool) != false
        else { return nil }

        var editable = DarwinBoolean(false)
        let canSetText = AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &editable)
        let textRoles = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
        guard textRoles.contains(role) || (canSetText == .success && editable.boolValue) else { return nil }
        let identifier = [kAXIdentifierAttribute, "AXDOMIdentifier"].lazy
            .compactMap { self.attribute($0, of: field) as? String }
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
