import Carbon.HIToolbox

final class GlobalHotkey {
    private var handler: EventHandlerRef?
    private var registration: EventHotKeyRef?
    private var shortcut: Shortcut?
    private var nextID: UInt32 = 1
    private var registeredID: UInt32 = 0
    private let action: () -> Void

    init(action: @escaping () -> Void) throws {
        self.action = action
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            let hotkey = Unmanaged<GlobalHotkey>.fromOpaque(context).takeUnretainedValue()
            var id = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            guard result == noErr, id.signature == 0x52504C59, id.id == hotkey.registeredID else {
                return OSStatus(eventNotHandledErr)
            }
            hotkey.action()
            return noErr
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard result == noErr else { throw ReplayFailure("Cannot install the replay shortcut (\(result)).") }
    }

    func register(_ shortcut: Shortcut) throws {
        guard self.shortcut != shortcut else { return }
        let id = EventHotKeyID(signature: 0x52504C59, id: nextID)
        nextID &+= 1
        var candidate: EventHotKeyRef?
        let result = RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, id,
                                        GetApplicationEventTarget(), 0, &candidate)
        guard result == noErr, let candidate else {
            throw ReplayFailure("Could not register \(shortcut.label). Try a different shortcut.")
        }
        if let registration { UnregisterEventHotKey(registration) }
        registration = candidate
        registeredID = id.id
        self.shortcut = shortcut
    }

    deinit {
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
    }
}
