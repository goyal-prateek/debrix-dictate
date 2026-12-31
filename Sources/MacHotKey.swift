import Carbon
import Foundation

@MainActor
final class MacHotKey: Trigger {
    nonisolated private static let signature: OSType = 0x4C444354
    private var handler: (@MainActor () -> Void)?
    private var eventHandler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?
    private var keyIsDown = false

    func install(_ handler: @escaping @MainActor () -> Void) throws {
        if hotKey != nil {
            self.handler = handler
            return
        }

        let target = GetEventDispatcherTarget()
        let types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let context = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(target, Self.receive, types.count, types, context, &eventHandler)
        guard installStatus == noErr else {
            throw HotKeyError.install(installStatus)
        }

        let keyID = EventHotKeyID(signature: Self.signature, id: 1)
        let registerStatus = RegisterEventHotKey(
            UInt32(kVK_Space), UInt32(controlKey | shiftKey), keyID, target, 0, &hotKey
        )
        guard registerStatus == noErr else {
            uninstall()
            throw HotKeyError.register(registerStatus)
        }
        self.handler = handler
    }

    func uninstall() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
        hotKey = nil
        eventHandler = nil
        handler = nil
        keyIsDown = false
    }

    isolated deinit {
        uninstall()
    }

    private static let receive: EventHandlerUPP = { _, event, context in
        guard let event, let context else { return OSStatus(eventNotHandledErr) }
        var keyID = EventHotKeyID()
        let status = GetEventParameter(
            event, OSType(kEventParamDirectObject), OSType(typeEventHotKeyID),
            nil, MemoryLayout<EventHotKeyID>.size, nil, &keyID
        )
        guard status == noErr, keyID.signature == MacHotKey.signature, keyID.id == 1 else {
            return OSStatus(eventNotHandledErr)
        }

        let hotKey = Unmanaged<MacHotKey>.fromOpaque(context).takeUnretainedValue()
        let isPress = GetEventKind(event) == UInt32(kEventHotKeyPressed)
        MainActor.assumeIsolated {
            if isPress, !hotKey.keyIsDown {
                hotKey.keyIsDown = true
                hotKey.handler?()
            } else if !isPress {
                hotKey.keyIsDown = false
            }
        }
        return noErr
    }
}

private enum HotKeyError: LocalizedError {
    case install(OSStatus)
    case register(OSStatus)

    var errorDescription: String? {
        switch self {
        case .install(let status):
            "Couldn’t listen for the dictation shortcut (\(status))."
        case .register(let status):
            "Couldn’t register Control–Shift–Space (\(status)). Use Start Dictation from the menu."
        }
    }
}
