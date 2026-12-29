import CoreAudio
import Foundation

struct InputDevice: Identifiable, Equatable {
    let objectID: AudioObjectID
    let uid: String
    let name: String
    var id: String { uid }
}

@MainActor
protocol InputDeviceSource: AnyObject {
    func devices() -> [InputDevice]
    func defaultID() -> AudioObjectID?
    func setDefault(_ device: InputDevice) throws
    func isMuted(_ device: InputDevice) -> Bool?
    func setMuted(_ muted: Bool, of device: InputDevice) throws
    func observeDevices(_ handler: @escaping @MainActor () -> Void) -> AnyObject?
    func observeMute(of device: InputDevice, _ handler: @escaping @MainActor () -> Void) -> AnyObject?
}

@MainActor
final class CoreAudioInputSource: InputDeviceSource {
    private let input = kAudioDevicePropertyScopeInput

    func devices() -> [InputDevice] {
        guard let ids = try? SystemAudioObject.allDevices() else { return [] }
        return ids.compactMap { id -> InputDevice? in
            guard id.readBool(kAudioDevicePropertyDeviceIsAlive),
                  id.readBool(kAudioDevicePropertyDeviceCanBeDefaultDevice, scope: input),
                  id.streamChannelCounts(scope: input).contains(where: { $0 > 0 }),
                  let uid = id.readString(kAudioDevicePropertyDeviceUID), !uid.isEmpty,
                  let name = id.readString(kAudioObjectPropertyName),
                  !name.hasPrefix(OutputDevice.aggregatePrefix) else { return nil }
            return InputDevice(objectID: id, uid: uid, name: name)
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func defaultID() -> AudioObjectID? {
        try? AudioObjectID.systemObject.read(kAudioHardwarePropertyDefaultInputDevice,
                                             as: AudioObjectID.unknown, context: "defaultInputDevice")
    }

    func setDefault(_ device: InputDevice) throws {
        try AudioObjectID.systemObject.write(kAudioHardwarePropertyDefaultInputDevice,
                                             value: device.objectID, context: "setDefaultInputDevice")
    }

    // Only offer device-wide mute. Turning down one channel can leave others live.
    func isMuted(_ device: InputDevice) -> Bool? {
        let id = device.objectID
        guard id.isSettable(kAudioDevicePropertyMute, scope: input),
              let value = try? id.read(kAudioDevicePropertyMute, scope: input,
                                       as: UInt32(0), context: "inputMute") else { return nil }
        return value != 0
    }

    func setMuted(_ muted: Bool, of device: InputDevice) throws {
        try device.objectID.write(kAudioDevicePropertyMute, scope: input,
                                  value: UInt32(muted ? 1 : 0), context: "setInputMute")
    }

    func observeDevices(_ handler: @escaping @MainActor () -> Void) -> AnyObject? {
        [
            PropertyListener(.systemObject, kAudioHardwarePropertyDevices, handler: handler),
            PropertyListener(.systemObject, kAudioHardwarePropertyDefaultInputDevice, handler: handler),
        ].compactMap { $0 } as NSArray
    }

    func observeMute(of device: InputDevice, _ handler: @escaping @MainActor () -> Void) -> AnyObject? {
        PropertyListener(device.objectID, kAudioDevicePropertyMute, scope: input, handler: handler)
    }
}
