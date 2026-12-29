import Carbon.HIToolbox

enum MicrophoneShortcut: String, CaseIterable, Codable {
    case off, controlOptionM, optionShiftCommandM

    var keys: String {
        switch self {
        case .off: ""
        case .controlOptionM: "⌃⌥M"
        case .optionShiftCommandM: "⌥⇧⌘M"
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .off: 0
        case .controlOptionM: UInt32(controlKey | optionKey)
        case .optionShiftCommandM: UInt32(optionKey | shiftKey | cmdKey)
        }
    }
}

/// Carbon delivers just the registered combination to the application event target.
/// The controller owns this token on the main thread for as long as the shortcut is enabled.
final class MicrophoneHotKey {
    private static let identifier = EventHotKeyID(signature: 0x41524D49, id: 1) // ARMI
    private var registration: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: @MainActor () -> Void
    private var held = false

    @MainActor
    init?(_ shortcut: MicrophoneShortcut, action: @escaping @MainActor () -> Void) {
        self.action = action
        var events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let target = GetApplicationEventTarget()
        guard shortcut != .off,
              InstallEventHandler(target, { _, event, context in
                  guard let event, let context else { return OSStatus(eventNotHandledErr) }
                  var id = EventHotKeyID()
                  guard GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                          EventParamType(typeEventHotKeyID), nil,
                                          MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                        id.signature == MicrophoneHotKey.identifier.signature, id.id == MicrophoneHotKey.identifier.id else {
                      return OSStatus(eventNotHandledErr)
                  }
                  let key = Unmanaged<MicrophoneHotKey>.fromOpaque(context).takeUnretainedValue()
                  let pressed = GetEventKind(event) == kEventHotKeyPressed
                  if pressed && !key.held { MainActor.assumeIsolated { key.action() } }
                  key.held = pressed
                  return noErr
              }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler) == noErr,
              RegisterEventHotKey(UInt32(kVK_ANSI_M), shortcut.modifiers, Self.identifier,
                                  target, 0, &registration) == noErr else { return nil }
    }

    deinit {
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
    }
}
