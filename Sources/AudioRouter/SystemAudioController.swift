import CoreAudio
import Foundation
import OSLog

private let systemAudioLog = Logger(subsystem: "dev.raidr.audiorouter", category: "SystemAudio")

@MainActor
protocol OutputDeviceSource: AnyObject {
    func devices() -> [OutputDevice]
    func defaultDeviceUID() -> String?
    /// Where macOS plays alerts. Usually, but not always, the same one.
    func alertDeviceUID() -> String?
    /// For both, as macOS's own menu does.
    func setDefault(_ device: OutputDevice) throws
    /// Whether the device has a volume of its own that can be set.
    func hasVolume(_ device: OutputDevice) -> Bool
    /// nil when the device has no volume that can be set.
    func volume(of device: OutputDevice) -> Float?
    func setVolume(_ value: Float, of device: OutputDevice)
    /// nil when the device has no mute control.
    func isMuted(_ device: OutputDevice) -> Bool?
    func setMuted(_ muted: Bool, of device: OutputDevice)
    /// Devices plugged in or out, and changes of the default one.
    func observeDevices(_ handler: @escaping @MainActor () -> Void) -> AnyObject?
    /// A device's streams, microphones included, sample rate or list of controls.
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
        var alertUID: String?
        /// The volume of the connected devices that have none of their own.
        var softwareVolumes: [String: SoftwareVolume] = [:]

        /// What to multiply the sound of each device by. Only those where that changes anything.
        var gains: [String: Float] { softwareVolumes.mapValues(\.gain).filter { $0.value != 1 } }
        /// The default output, if its volume is AudioRouter's.
        var softwareDefault: OutputDevice? {
            devices.first { $0.uid == defaultUID && softwareVolumes[$0.uid] != nil }
        }
    }

    @Published private(set) var outputs = Outputs()
    /// Only devices whose volume can be set, by macOS or by AudioRouter, have an entry. Same for mutes.
    @Published private(set) var deviceVolumes: [String: Float] = [:]
    @Published private(set) var deviceMutes: [String: Bool] = [:]
    @Published private(set) var alertVolume: Float = 0.5

    var devices: [OutputDevice] { outputs.devices }
    var defaultDeviceUID: String? { outputs.defaultUID }

    /// Some devices only get their own volume a moment after they connect. macOS should say so, but
    /// a driver can forget, and then both would turn the sound down. So look again a few times.
    static let controlsCheckDelays: [TimeInterval] = [1, 4, 10]

    private let source: any OutputDeviceSource
    private let alert: any AlertVolumeControlling
    private let scheduler: any Scheduling
    private let store: AppPreferenceStore
    /// Also those of devices that aren't connected.
    private var savedSoftwareVolumes: [String: SoftwareVolume]
    private var deviceListener: AnyObject?
    private var formatListeners: [AudioObjectID: AnyObject] = [:]
    private var volumeListeners: [AudioObjectID: AnyObject] = [:]
    private var nextControlsCheck: ScheduledAction?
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
         scheduler: any Scheduling = SystemScheduler(),
         store: AppPreferenceStore = AppPreferenceStore()) {
        self.store = store
        savedSoftwareVolumes = store.loadSoftwareVolumes()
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
        var current = Outputs(devices: source.devices(), defaultUID: source.defaultDeviceUID(), alertUID: source.alertDeviceUID())
        for device in current.devices where device.canHaveSoftwareVolume {
            if source.hasVolume(device) {
                forgetSoftwareVolume(of: device)
            } else {
                current.softwareVolumes[device.uid] = savedSoftwareVolumes[device.uid] ?? SoftwareVolume()
            }
        }
        guard current != outputs else { return false }
        let software = Set(current.softwareVolumes.keys), before = Set(outputs.softwareVolumes.keys)
        let devicesChanged = current.devices != devices || software != before
        // These only listen to the controls there were.
        for device in current.devices where software.contains(device.uid) != before.contains(device.uid) {
            volumeListeners[device.objectID] = nil
        }
        outputs = current
        if !software.subtracting(before).isEmpty { checkControlsLater(Self.controlsCheckDelays[...]) }
        guard devicesChanged else { return false }
        formatListeners = listeners(formatListeners) { [weak self] device in
            self?.source.observeFormat(of: device) { self?.refreshDevicesSoon.trigger() }
        }
        return true
    }

    private func checkControlsLater(_ delays: ArraySlice<TimeInterval>) {
        guard let delay = delays.first, !outputs.softwareVolumes.isEmpty else { return nextControlsCheck = nil }
        nextControlsCheck = scheduler.schedule(after: delay) { [weak self] in
            guard let self else { return }
            checkControlsLater(delays.dropFirst())
            if devices.contains(where: { outputs.softwareVolumes[$0.uid] != nil && source.hasVolume($0) }) { refreshDevices() }
        }
    }

    /// The device has its own now. Coming back to an old value some day would be a surprise.
    private func forgetSoftwareVolume(of device: OutputDevice) {
        guard let saved = savedSoftwareVolumes.removeValue(forKey: device.uid) else { return }
        store.saveSoftwareVolumes(savedSoftwareVolumes)
        // Something muted mustn't start to sound because of this.
        if saved.isMuted, source.isMuted(device) == false { source.setMuted(true, of: device) }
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
            let software = outputs.softwareVolumes[device.uid]
            volumes[device.uid] = software?.volume ?? source.volume(of: device)
            mutes[device.uid] = isMuted(own: source.isMuted(device), software)
        }
        if volumes != deviceVolumes { deviceVolumes = volumes }
        if mutes != deviceMutes { deviceMutes = mutes }
    }

    func setDefaultDevice(_ device: OutputDevice) {
        // A device that was turned down gets its routes first. Otherwise it would play at full
        // volume until they're ready.
        let previous = outputs, isTurnedDown = outputs.gains[device.uid] != nil
        var chosen = outputs
        (chosen.defaultUID, chosen.alertUID) = (device.uid, device.uid)
        if isTurnedDown, chosen != previous { outputs = chosen }
        do {
            try source.setDefault(device)
            if outputs != chosen { outputs = chosen }
        } catch {
            if outputs != previous { outputs = previous }
            systemAudioLog.error("failed to set default output device: \(error, privacy: .public)")
        }
    }

    func adjustDefaultVolume(steps: Int) {
        // Volume listeners are suspended while the panel is closed.
        guard steps != 0, let uid = source.defaultDeviceUID(),
              let device = devices.first(where: { $0.uid == uid }),
              let volume = softwareVolume(of: device)?.volume ?? source.volume(of: device) else { return }
        setVolume(min(1, max(0, volume + Float(steps) * 0.05)), for: device)
    }

    /// nil if the device has its own. Some only get it a moment after they connect, and then both
    /// would turn it down.
    private func softwareVolume(of device: OutputDevice) -> SoftwareVolume? {
        if outputs.softwareVolumes[device.uid] != nil, source.hasVolume(device) { refreshDevices() }
        return outputs.softwareVolumes[device.uid]
    }

    func setVolume(_ value: Float, for device: OutputDevice) {
        let software = softwareVolume(of: device)
        guard !isMuted(device) else { return }
        if software != nil {
            return setSoftwareVolume(SoftwareVolume(volume: value), for: device)
        }
        deviceVolumes[device.uid] = value
        source.setVolume(value, of: device)
    }

    private func setSoftwareVolume(_ value: SoftwareVolume, for device: OutputDevice) {
        guard value != outputs.softwareVolumes[device.uid] else { return }
        savedSoftwareVolumes[device.uid] = value
        store.saveSoftwareVolumes(savedSoftwareVolumes)
        deviceVolumes[device.uid] = value.volume
        deviceMutes[device.uid] = isMuted(own: source.isMuted(device), value)
        outputs.softwareVolumes[device.uid] = value
    }

    /// One press of a volume key. Like in macOS, turning up a muted device unmutes it.
    func stepVolume(of device: OutputDevice, up: Bool, fine: Bool) {
        guard let volume = volume(of: device) else { return }
        if up, isMuted(device) { toggleMute(for: device) }
        setVolume(SoftwareVolume.stepped(volume, up: up, fine: fine), for: device)
    }

    /// Whichever of the two it has.
    func volume(of device: OutputDevice) -> Float? { softwareVolume(of: device)?.volume ?? source.volume(of: device) }

    /// Whether macOS can change the device's volume by itself right now, even if it couldn't before.
    func hasOwnVolume(_ device: OutputDevice) -> Bool { source.hasVolume(device) }

    func isMuted(_ device: OutputDevice) -> Bool {
        isMuted(own: source.isMuted(device), outputs.softwareVolumes[device.uid]) ?? false
    }

    /// A device muted by AudioRouter can turn out to have a mute of its own later. Either of them
    /// silences it, so they're shown and changed as one. nil if it has neither.
    private func isMuted(own: Bool?, _ software: SoftwareVolume?) -> Bool? {
        own == nil && software == nil ? nil : own == true || software?.isMuted == true
    }

    func toggleMute(for device: OutputDevice) {
        if let software = softwareVolume(of: device) {
            let mute = !isMuted(device)
            // Some devices can be muted even though their volume can't be changed.
            let hasOwnMute = source.isMuted(device) != nil
            if hasOwnMute { source.setMuted(mute, of: device) }
            setSoftwareVolume(SoftwareVolume(volume: software.volume, isMuted: mute && !hasOwnMute), for: device)
            return deviceMutes[device.uid] = mute
        }
        guard let current = deviceMutes[device.uid] ?? source.isMuted(device) else { return }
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
    func alertDeviceUID() -> String? { OutputDevice.alertUID() }
    func setDefault(_ device: OutputDevice) throws { try SystemAudioObject.setDefaultOutputDevice(device.objectID) }
    func hasVolume(_ device: OutputDevice) -> Bool { !device.objectID.settableVolumeElements().isEmpty }
    func volume(of device: OutputDevice) -> Float? { device.objectID.readOutputVolume() }
    func setVolume(_ value: Float, of device: OutputDevice) { device.objectID.setOutputVolume(value) }
    func isMuted(_ device: OutputDevice) -> Bool? { device.objectID.readOutputMuted() }
    func setMuted(_ muted: Bool, of device: OutputDevice) { device.objectID.setOutputMuted(muted) }

    func observeDevices(_ handler: @escaping @MainActor () -> Void) -> AnyObject? {
        [
            PropertyListener(.systemObject, kAudioHardwarePropertyDevices, handler: handler),
            PropertyListener(.systemObject, kAudioHardwarePropertyDefaultOutputDevice, handler: handler),
            PropertyListener(.systemObject, kAudioHardwarePropertyDefaultSystemOutputDevice, handler: handler),
        ].compactMap { $0 } as NSArray
    }

    func observeFormat(of device: OutputDevice, _ handler: @escaping @MainActor () -> Void) -> AnyObject? {
        [
            PropertyListener(device.objectID, kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeOutput, handler: handler),
            PropertyListener(device.objectID, kAudioDevicePropertyStreamConfiguration, scope: kAudioDevicePropertyScopeInput, handler: handler),
            PropertyListener(device.objectID, kAudioDevicePropertyNominalSampleRate, handler: handler),
            PropertyListener(device.objectID, kAudioDevicePropertyPreferredChannelsForStereo, scope: kAudioDevicePropertyScopeOutput, handler: handler),
            PropertyListener(device.objectID, kAudioObjectPropertyControlList, handler: handler),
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
