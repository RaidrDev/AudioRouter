import CoreAudio
import Foundation
import OSLog

private let systemAudioLog = Logger(subsystem: "dev.raidr.audiorouter", category: "SystemAudio")

@MainActor
protocol OutputDeviceSource: AnyObject {
    func devices() -> [OutputDevice]
    func defaultDeviceUID() -> String?
    func setDefault(_ device: OutputDevice) throws
    /// nil when the device has no volume that can be set.
    func volume(of device: OutputDevice) -> Float?
    func setVolume(_ value: Float, of device: OutputDevice)
    /// nil when the device has no mute control.
    func isMuted(_ device: OutputDevice) -> Bool?
    func setMuted(_ muted: Bool, of device: OutputDevice)
    /// Devices plugged in or out, and changes of the default one.
    func observeDevices(_ handler: @escaping @MainActor () -> Void) -> AnyObject?
    /// A device's streams, microphones included, or sample rate.
    func observeFormat(of device: OutputDevice, _ handler: @escaping @MainActor () -> Void) -> AnyObject?
    /// A device's volume or mute, e.g. from the keyboard.
    func observeVolume(of device: OutputDevice, _ handler: @escaping @MainActor () -> Void) -> AnyObject?
}

@MainActor
protocol AlertVolumeControlling: AnyObject {
    func read() -> Float?
    func write(_ value: Float)
}

/// The connected output devices, the system default, and each one's volume/mute. Reacts to
/// Core Audio notifications instead of polling, and only follows volumes while the panel is
/// open. The alert ("sound effects") volume isn't a Core Audio property — it's only reachable
/// through the scripting command AppleScript and Shortcuts use, so it's read when the panel opens.
@MainActor
final class SystemAudioController: ObservableObject {
    /// Published as one value: seeing a new default before the device it refers to would make
    /// routes jump around for a moment.
    struct Outputs: Equatable {
        var devices: [OutputDevice] = []
        var defaultUID: String?
    }

    @Published private(set) var outputs = Outputs()
    /// Only devices whose volume can be set have an entry. Same for mutes.
    @Published private(set) var deviceVolumes: [String: Float] = [:]
    @Published private(set) var deviceMutes: [String: Bool] = [:]
    @Published private(set) var alertVolume: Float = 0.5

    var devices: [OutputDevice] { outputs.devices }
    var defaultDeviceUID: String? { outputs.defaultUID }

    private let source: any OutputDeviceSource
    private let alert: any AlertVolumeControlling
    private let scheduler: any Scheduling
    private var deviceListener: AnyObject?
    private var formatListeners: [AudioObjectID: AnyObject] = [:]
    private var volumeListeners: [AudioObjectID: AnyObject] = [:]
    private var isStarted = false
    private var isPanelVisible = false
    private lazy var refreshDevicesSoon = Coalescer(scheduler: scheduler, delay: 0.1) { [weak self] in self?.refreshDevices() }
    private lazy var refreshVolumesSoon = Coalescer(scheduler: scheduler, delay: 0.05) { [weak self] in self?.refreshVolumes() }
    private lazy var writeAlertSoon = Coalescer(scheduler: scheduler, delay: 0.1) { [weak self] in
        guard let self else { return }
        alert.write(alertVolume)
    }

    init(source: any OutputDeviceSource = CoreAudioDeviceSource(),
         alert: any AlertVolumeControlling = ScriptedAlertVolume(),
         scheduler: any Scheduling = SystemScheduler()) {
        self.source = source
        self.alert = alert
        self.scheduler = scheduler
    }

    /// Safe to call any number of times; only the first does anything.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        deviceListener = source.observeDevices { [weak self] in self?.refreshDevicesSoon.trigger() }
        refreshDevices()
    }

    func setPanelVisible(_ visible: Bool) {
        guard visible != isPanelVisible else { return }
        isPanelVisible = visible
        guard visible else {
            volumeListeners.removeAll()
            return
        }
        _ = updateOutputs()
        updateVolumeListeners()
        refreshVolumes()
        if let value = alert.read(), value != alertVolume { alertVolume = value }
    }

    func refreshDevices() {
        guard updateOutputs(), isPanelVisible else { return }
        updateVolumeListeners()
        refreshVolumes()
    }

    /// Returns whether the device list changed, including the formats.
    private func updateOutputs() -> Bool {
        let current = Outputs(devices: source.devices(), defaultUID: source.defaultDeviceUID())
        guard current != outputs else { return false }
        let devicesChanged = current.devices != devices
        outputs = current
        guard devicesChanged else { return false }
        formatListeners = listeners(formatListeners) { [weak self] device in
            self?.source.observeFormat(of: device) { self?.refreshDevicesSoon.trigger() }
        }
        return true
    }

    private func updateVolumeListeners() {
        volumeListeners = listeners(volumeListeners) { [weak self] device in
            self?.source.observeVolume(of: device) { self?.refreshVolumesSoon.trigger() }
        }
    }

    private func listeners(_ existing: [AudioObjectID: AnyObject], make: (OutputDevice) -> AnyObject?) -> [AudioObjectID: AnyObject] {
        var result: [AudioObjectID: AnyObject] = [:]
        for device in devices { result[device.objectID] = existing[device.objectID] ?? make(device) }
        return result
    }

    private func refreshVolumes() {
        guard isPanelVisible else { return }
        var volumes: [String: Float] = [:]
        var mutes: [String: Bool] = [:]
        for device in devices {
            volumes[device.uid] = source.volume(of: device)
            mutes[device.uid] = source.isMuted(device)
        }
        if volumes != deviceVolumes { deviceVolumes = volumes }
        if mutes != deviceMutes { deviceMutes = mutes }
    }

    func setDefaultDevice(_ device: OutputDevice) {
        do {
            try source.setDefault(device)
            outputs.defaultUID = device.uid
        } catch {
            systemAudioLog.error("failed to set default output device: \(error, privacy: .public)")
        }
    }

    func adjustDefaultVolume(steps: Int) {
        // Volume listeners are suspended while the panel is closed.
        guard steps != 0, let uid = source.defaultDeviceUID(),
              let device = devices.first(where: { $0.uid == uid }),
              let volume = source.volume(of: device) else { return }
        setVolume(min(1, max(0, volume + Float(steps) * 0.05)), for: device)
    }

    func setVolume(_ value: Float, for device: OutputDevice) {
        guard source.isMuted(device) != true else { return }
        deviceVolumes[device.uid] = value
        source.setVolume(value, of: device)
    }

    func toggleMute(for device: OutputDevice) {
        guard let current = deviceMutes[device.uid] else { return }
        deviceMutes[device.uid] = !current
        source.setMuted(!current, of: device)
    }

    func setAlertVolume(_ value: Float) {
        alertVolume = value
        writeAlertSoon.trigger()
    }
}

@MainActor
final class CoreAudioDeviceSource: OutputDeviceSource {
    func devices() -> [OutputDevice] { OutputDevice.listAll() }
    func defaultDeviceUID() -> String? { OutputDevice.systemDefaultUID() }
    func setDefault(_ device: OutputDevice) throws { try SystemAudioObject.setDefaultOutputDevice(device.objectID) }
    func volume(of device: OutputDevice) -> Float? { device.objectID.readOutputVolume() }
    func setVolume(_ value: Float, of device: OutputDevice) { device.objectID.setOutputVolume(value) }
    func isMuted(_ device: OutputDevice) -> Bool? { device.objectID.readOutputMuted() }
    func setMuted(_ muted: Bool, of device: OutputDevice) { device.objectID.setOutputMuted(muted) }

    func observeDevices(_ handler: @escaping @MainActor () -> Void) -> AnyObject? {
        [
            PropertyListener(.systemObject, kAudioHardwarePropertyDevices, handler: handler),
            PropertyListener(.systemObject, kAudioHardwarePropertyDefaultOutputDevice, handler: handler),
        ].compactMap { $0 } as NSArray
    }

    func observeFormat(of device: OutputDevice, _ handler: @escaping @MainActor () -> Void) -> AnyObject? {
        [
            PropertyListener(device.objectID, kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeOutput, handler: handler),
            PropertyListener(device.objectID, kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput, handler: handler),
            PropertyListener(device.objectID, kAudioDevicePropertyNominalSampleRate, handler: handler),
            PropertyListener(device.objectID, kAudioDevicePropertyPreferredChannelsForStereo, scope: kAudioDevicePropertyScopeOutput, handler: handler),
        ].compactMap { $0 } as NSArray
    }

    func observeVolume(of device: OutputDevice, _ handler: @escaping @MainActor () -> Void) -> AnyObject? {
        let elements = device.objectID.settableVolumeElements().map {
            PropertyListener(device.objectID, kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: $0, handler: handler)
        }
        let mute = PropertyListener(device.objectID, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, handler: handler)
        return (elements + [mute]).compactMap { $0 } as NSArray
    }
}

@MainActor
final class ScriptedAlertVolume: AlertVolumeControlling {
    func read() -> Float? {
        guard let result = run("get alert volume of (get volume settings)") else { return nil }
        return Float(result.int32Value) / 100
    }

    func write(_ value: Float) {
        _ = run("set volume alert volume \(Int((value * 100).rounded()))")
    }

    private func run(_ command: String) -> NSAppleEventDescriptor? {
        var error: NSDictionary?
        let result = NSAppleScript(source: command)?.executeAndReturnError(&error)
        if let error {
            systemAudioLog.error("'\(command, privacy: .public)' failed: \(error, privacy: .public)")
            return nil
        }
        return result
    }
}
