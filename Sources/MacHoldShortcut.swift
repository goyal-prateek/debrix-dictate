import AppKit
import Carbon
import CoreGraphics

struct HoldShortcut: Codable, Equatable {
    struct Key: Codable, Equatable {
        let code: UInt16
        let label: String
    }

    static let globe = HoldShortcut(keys: [Key(code: UInt16(kVK_Function), label: "Globe / Fn")])!

    let keys: [Key]

    init?(keys: [Key]) {
        guard (1...2).contains(keys.count), Set(keys.map(\.code)).count == keys.count else { return nil }
        let modifiers = keys.filter { KeyboardModifiers.contains($0.code) }
        if keys.count == 1 {
            guard !modifiers.isEmpty || Self.functionKeys.contains(Int(keys[0].code)) else { return nil }
        } else {
            guard !modifiers.isEmpty else { return nil }
        }
        self.keys = keys
    }

    var label: String { keys.map(\.label).joined(separator: " + ") }

    var filteredEventTypes: Set<CGEventType> {
        if keys.contains(where: { !KeyboardModifiers.contains($0.code) }) {
            // Keep both halves of a chord on the same tap so they arrive in order.
            return [.keyDown, .keyUp, .flagsChanged]
        }
        if keys.contains(where: { $0.code == UInt16(kVK_Function) }) {
            return [.flagsChanged]
        }
        return []
    }

    private static let functionKeys = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
    ]

    static func key(for event: NSEvent) -> Key {
        let code = event.keyCode
        let names = [
            kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Delete",
            kVK_ForwardDelete: "Forward Delete", kVK_LeftArrow: "←", kVK_RightArrow: "→",
            kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        ]
        let characters = event.charactersIgnoringModifiers?.uppercased()
        let printable = characters.flatMap { text in
            text.first?.isLetter == true || text.first?.isNumber == true ? text : nil
        }
        let label = KeyboardModifiers.label(for: code) ?? names[Int(code)] ?? printable ?? "Key \(code)"
        return Key(code: code, label: functionKeys.firstIndex(of: Int(code)).map { "F\($0 + 1)" } ?? label)
    }
}

enum HoldShortcutEvent: Equatable {
    case pressed, released, cancelled
}

struct HoldShortcutState {
    private let keys: Set<UInt16>
    private(set) var down = Set<UInt16>()
    private var suppressed = Set<UInt16>()
    private var active = false
    private var blocked = false

    init(shortcut: HoldShortcut) {
        keys = Set(shortcut.keys.map(\.code))
    }

    mutating func update(key: UInt16, pressed: Bool) -> (event: HoldShortcutEvent?, consume: Bool) {
        if down.contains(key) == pressed { return (nil, suppressed.contains(key)) }

        if pressed { down.insert(key) } else { down.remove(key) }
        let belongs = keys.contains(key)
        var event: HoldShortcutEvent?
        if active, pressed, !belongs {
            active = false
            blocked = true
            event = .cancelled
        } else if active, !pressed, belongs {
            active = false
            blocked = true
            event = .released
        } else if !blocked, pressed, down == keys,
                  !KeyboardModifiers.contains(key) || keys.allSatisfy(KeyboardModifiers.contains) {
            active = true
            event = .pressed
        }

        if pressed, belongs, (key == UInt16(kVK_Function) && down.isSubset(of: keys)
            || event == .pressed && !KeyboardModifiers.contains(key)) {
            suppressed.insert(key)
        }
        if down.isDisjoint(with: keys) { blocked = false }
        let consume = pressed ? suppressed.contains(key) : suppressed.remove(key) != nil
        return (event, consume)
    }

    mutating func reset(down: Set<UInt16>) -> HoldShortcutEvent? {
        let event: HoldShortcutEvent? = active ? .cancelled : nil
        self.down = down
        active = false
        blocked = !down.isDisjoint(with: keys)
        suppressed.removeAll()
        return event
    }

    func isSuppressed(_ key: UInt16) -> Bool { suppressed.contains(key) }
}

@MainActor
final class MacHoldShortcut {
    private struct Tap {
        let port: CFMachPort
        let source: CFRunLoopSource
    }

    private var taps: [Tap] = []
    private var state = HoldShortcutState(shortcut: .globe)
    private var handler: ((HoldShortcutEvent) -> Void)?
    private var installation = 0

    var isListening: Bool {
        !taps.isEmpty && taps.allSatisfy { CFMachPortIsValid($0.port) && CGEvent.tapIsEnabled(tap: $0.port) }
    }

    func install(_ shortcut: HoldShortcut, handler: @escaping (HoldShortcutEvent) -> Void) -> Bool {
        uninstall()
        let allEvents: Set<CGEventType> = [.keyDown, .keyUp, .flagsChanged]
        let filtered = shortcut.filteredEventTypes
        let observed = allEvents.subtracting(filtered)
        // A passive tap lets typing proceed even while the main thread is busy.
        if !addTap(for: observed, options: .listenOnly) || !addTap(for: filtered, options: .defaultTap) {
            uninstall()
            // Modifier-only shortcuts can still be detected without suppressing keys.
            guard filtered == [.flagsChanged], addTap(for: allEvents, options: .listenOnly) else { return false }
        }
        self.handler = handler
        state = HoldShortcutState(shortcut: shortcut)
        _ = state.reset(down: Self.downModifiers())
        for tap in taps {
            CFRunLoopAddSource(CFRunLoopGetMain(), tap.source, .commonModes)
            CGEvent.tapEnable(tap: tap.port, enable: true)
        }
        guard isListening else {
            uninstall()
            return false
        }
        return true
    }

    private func addTap(for events: Set<CGEventType>, options: CGEventTapOptions) -> Bool {
        guard !events.isEmpty else { return true }
        let mask = events.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
            options: options, eventsOfInterest: mask, callback: Self.receive,
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return false }
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            CFMachPortInvalidate(port)
            return false
        }
        taps.append(Tap(port: port, source: source))
        return true
    }

    func uninstall() {
        installation += 1
        for tap in taps {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), tap.source, .commonModes)
            CFMachPortInvalidate(tap.port)
        }
        taps.removeAll()
        handler = nil
    }

    isolated deinit { uninstall() }

    private static let receive: CGEventTapCallBack = { _, type, event, context in
        guard let context else { return Unmanaged.passUnretained(event) }
        if type != .tapDisabledByTimeout, type != .tapDisabledByUserInput,
           event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid()) {
            return Unmanaged.passUnretained(event)
        }
        let shortcut = Unmanaged<MacHoldShortcut>.fromOpaque(context).takeUnretainedValue()
        let key = UInt16(exactly: event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags.rawValue
        let repeats = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let consume = MainActor.assumeIsolated {
            shortcut.handle(type, key: key, flags: flags, repeats: repeats)
        }
        return consume ? nil : Unmanaged.passUnretained(event)
    }

    private func handle(_ type: CGEventType, key: UInt16?, flags: UInt64, repeats: Bool) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            publish(state.reset(down: Self.downModifiers()))
            for tap in taps { CGEvent.tapEnable(tap: tap.port, enable: true) }
            return false
        }

        guard let key else { return false }
        let pressed: Bool
        switch type {
        case .flagsChanged:
            guard let down = KeyboardModifiers.isDown(key, flags: flags) else { return false }
            pressed = down
        case .keyDown:
            if repeats { return state.isSuppressed(key) }
            pressed = true
        case .keyUp:
            pressed = false
        default:
            return false
        }
        let change = state.update(key: key, pressed: pressed)
        publish(change.event)
        return change.consume
    }

    private func publish(_ event: HoldShortcutEvent?) {
        guard let event else { return }
        let currentInstallation = installation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.installation == currentInstallation else { return }
            self.handler?(event)
        }
    }

    private static func downModifiers() -> Set<UInt16> {
        let flags = CGEventSource.flagsState(.combinedSessionState).rawValue
        return Set(KeyboardModifiers.codes.filter { KeyboardModifiers.isDown($0, flags: flags) == true })
    }
}

enum KeyboardModifiers {
    private struct Modifier {
        let label: String
        let group: CGEventFlags
        let side: UInt64
        let sides: UInt64
    }

    // NX_DEVICE*KEYMASK bits distinguish the left and right keys within each modifier group.
    private static let modifiers: [UInt16: Modifier] = [
        UInt16(kVK_Function): Modifier(label: "Globe / Fn", group: .maskSecondaryFn, side: 0, sides: 0),
        UInt16(kVK_Control): Modifier(label: "Left Control", group: .maskControl, side: 0x0001, sides: 0x2001),
        UInt16(kVK_RightControl): Modifier(label: "Right Control", group: .maskControl, side: 0x2000, sides: 0x2001),
        UInt16(kVK_Shift): Modifier(label: "Left Shift", group: .maskShift, side: 0x0002, sides: 0x0006),
        UInt16(kVK_RightShift): Modifier(label: "Right Shift", group: .maskShift, side: 0x0004, sides: 0x0006),
        UInt16(kVK_Command): Modifier(label: "Left Command", group: .maskCommand, side: 0x0008, sides: 0x0018),
        UInt16(kVK_RightCommand): Modifier(label: "Right Command", group: .maskCommand, side: 0x0010, sides: 0x0018),
        UInt16(kVK_Option): Modifier(label: "Left Option", group: .maskAlternate, side: 0x0020, sides: 0x0060),
        UInt16(kVK_RightOption): Modifier(label: "Right Option", group: .maskAlternate, side: 0x0040, sides: 0x0060),
    ]

    static var codes: [UInt16] { Array(modifiers.keys) }
    static func contains(_ code: UInt16) -> Bool { modifiers[code] != nil }
    static func label(for code: UInt16) -> String? { modifiers[code]?.label }

    static func isDown(_ code: UInt16, flags: UInt64) -> Bool? {
        guard let modifier = modifiers[code] else { return nil }
        if flags & modifier.sides != 0 { return flags & modifier.side != 0 }
        return flags & modifier.group.rawValue != 0
    }
}

@MainActor
enum HoldShortcutRecorder {
    static func choose() -> HoldShortcut? {
        let alert = NSAlert()
        alert.messageText = "Hold to Dictate Shortcut"
        alert.informativeText = "Press a modifier or function key, or hold a modifier and press a second key."
        let preview = NSTextField(labelWithString: "Waiting for keys…")
        preview.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
        preview.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        alert.accessoryView = preview
        let use = alert.addButton(withTitle: "Use Shortcut")
        use.isEnabled = false
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"

        var down = Set<UInt16>()
        var keys: [HoldShortcut.Key] = []
        var candidate: HoldShortcut?
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown, .keyUp]) { event in
            guard NSApplication.shared.modalWindow === alert.window else { return event }
            if down.isEmpty, event.keyCode == UInt16(kVK_Escape) { return event }
            if down.isEmpty, event.keyCode == UInt16(kVK_Return), candidate != nil { return event }
            let pressed: Bool
            if event.type == .flagsChanged {
                guard let current = KeyboardModifiers.isDown(event.keyCode, flags: UInt64(event.modifierFlags.rawValue))
                else { return event }
                pressed = current
            } else {
                pressed = event.type == .keyDown
            }
            if pressed {
                if down.isEmpty { keys.removeAll() }
                if down.insert(event.keyCode).inserted { keys.append(HoldShortcut.key(for: event)) }
                candidate = HoldShortcut(keys: keys)
                preview.stringValue = candidate?.label ?? keys.map(\.label).joined(separator: " + ")
                use.isEnabled = false
            } else {
                down.remove(event.keyCode)
                use.isEnabled = down.isEmpty && candidate != nil
                if down.isEmpty, candidate == nil { preview.stringValue = "That combination is unavailable. Try again." }
            }
            return nil
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        NSApplication.shared.activate()
        return alert.runModal() == .alertFirstButtonReturn ? candidate : nil
    }
}
