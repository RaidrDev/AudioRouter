import CoreAudio
import Foundation

/// Time only moves when a test says so.
@MainActor
final class ManualScheduler: Scheduling {
    private(set) var now: TimeInterval = 1000
    private var timeAsleep: TimeInterval = 0
    var nowIncludingSleep: TimeInterval { now + timeAsleep }
    private var pending: [Int: (due: TimeInterval, action: @MainActor () -> Void)] = [:]
    private var nextID = 0
    var pendingCount: Int { pending.count }

    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> ScheduledAction {
        nextID += 1
        let id = nextID
        pending[id] = (now + delay, action)
        return ScheduledAction { [weak self] in MainActor.assumeIsolated { _ = self?.pending.removeValue(forKey: id) } }
    }

    /// Timers stop while the Mac sleeps.
    func sleep(for interval: TimeInterval) { timeAsleep += interval }

    func advance(by interval: TimeInterval) {
        let end = now + interval
        while let next = pending.filter({ $0.value.due <= end }).min(by: { ($0.value.due, $0.key) < ($1.value.due, $1.key) }) {
            pending[next.key] = nil
            now = max(now, next.value.due)
            next.value.action()
        }
        now = end
    }
}

@MainActor
final class FakeRoute: AppRoute {
    let process: AudioProcess
    /// nil when the route only silences the app.
    let device: OutputDevice?
    let source: OutputDevice?
    var gain: Float
    var equalizerGains = EqualizerSettings.flat
    var level: Float = 0.5
    private var io = ProcessRouter.DeviceIO()
    var stopStatus: OSStatus = noErr
    var isRunning: Bool { !isStopped && io.isRunning }
    private(set) var isStopped = false
    private(set) var starts = 0
    private var callbacks: UInt32 = 0
    /// A device that works has always asked for more audio since the last look.
    var callbackCount: UInt32 {
        if isRunning, responds { callbacks += 1 }
        return callbacks
    }
    var responds = true
    var cutCount: UInt32 = 0
    var isSilent = false
    var holeCheckCount: UInt32 = 0
    var scatteredHoleCount: UInt32 = 0
    private var sounds: UInt32 = 0
    /// While it's heard, there has always been more sound since the last look.
    var soundCount: UInt32 {
        if isRunning, level > 0 { sounds += 1 }
        return max(sounds, cutCount > 0 ? 1 : 0)
    }
    var startError: (any Error)?

    init(process: AudioProcess, device: OutputDevice?, source: OutputDevice? = nil, gain: Float) {
        self.process = process
        self.device = device
        self.source = source
        self.gain = gain
    }

    func start() throws {
        if let startError { throw startError }
        try io.start { starts += 1; return noErr }
    }
    func suspend() { io.suspend { stopStatus } }
    var onStop: () -> Void = {}
    func stop() { isStopped = true; onStop() }
}

@MainActor
final class FakePermission: PermissionProviding {
    var status: AudioCapturePermission.Status
    var requests = 0
    var answer: AudioCapturePermission.Status = .authorized
    init(_ status: AudioCapturePermission.Status) { self.status = status }

    func request(completion: @escaping @MainActor () -> Void) {
        requests += 1
        status = answer
        completion()
    }
}

/// Counts observers still alive, to prove nothing is registered twice.
@MainActor
final class ObserverList {
    private final class Token {}
    private var handlers: [(token: () -> AnyObject?, handler: @MainActor () -> Void)] = []
    var liveCount: Int { handlers.count { $0.token() != nil } }

    func add(_ handler: @escaping @MainActor () -> Void) -> AnyObject {
        let token = Token()
        handlers.append(({ [weak token] in token }, handler))
        return token
    }

    func fire() { for entry in handlers where entry.token() != nil { entry.handler() } }
}

@MainActor
final class FakeProcessSource: AudioProcessSource {
    struct Entry { var pid: pid_t; var identity: ProcessIdentity; var playing: Bool; var outputs: [AudioObjectID] = [] }
    var entries: [AudioObjectID: Entry] = [:]
    let list = ObserverList(), activity = ObserverList(), applications = ObserverList()
    var enumerations = 0
    var identityLookups = 0

    func add(_ objectID: AudioObjectID, pid: pid_t, app: String, playing: Bool) {
        entries[objectID] = Entry(pid: pid, identity: ProcessIdentity(key: app, name: app, bundleURL: nil, kind: .app), playing: playing)
    }

    func objectIDs() -> [AudioObjectID]? { enumerations += 1; return entries.keys.sorted() }
    func pid(of objectID: AudioObjectID) -> pid_t? { entries[objectID]?.pid }
    func identity(of objectID: AudioObjectID, pid: pid_t) -> ProcessIdentity { identityLookups += 1; return entries[objectID]!.identity }
    func isPlaying(_ objectID: AudioObjectID) -> Bool { entries[objectID]?.playing ?? false }
    func outputDevices(of objectID: AudioObjectID) -> [AudioObjectID] { entries[objectID].map { $0.playing ? $0.outputs : [] } ?? [] }
    func observeProcessList(_ handler: @escaping @MainActor () -> Void) -> AnyObject? { list.add(handler) }
    func observeActivity(of objectID: AudioObjectID, _ handler: @escaping @MainActor () -> Void) -> AnyObject? { activity.add(handler) }
    func observeApplications(_ handler: @escaping @MainActor () -> Void) -> AnyObject? { applications.add(handler) }
}

@MainActor
final class FakeDeviceSource: OutputDeviceSource {
    var list: [OutputDevice] = []
    var defaultUID: String?
    var volumes: [String: Float] = [:]
    var mutes: [String: Bool] = [:]
    var enumerations = 0
    let deviceChanges = ObserverList(), formatChanges = ObserverList(), volumeChanges = ObserverList()
    private(set) var volumeReads = 0
    private(set) var muteReads = 0

    func devices() -> [OutputDevice] { enumerations += 1; return list }
    func defaultDeviceUID() -> String? { defaultUID }
    /// nil if it's the default one, like almost always.
    var separateAlertUID: String?
    func alertDeviceUID() -> String? { separateAlertUID ?? defaultUID }
    var rejectDefault = false
    var onSetDefault: () -> Void = {}
    func setDefault(_ device: OutputDevice) throws {
        onSetDefault()
        if rejectDefault { throw CoreAudioError.noResponse }
        defaultUID = device.uid
        separateAlertUID = nil
    }
    func hasVolume(_ device: OutputDevice) -> Bool { volumes[device.uid] != nil }
    func volume(of device: OutputDevice) -> Float? {
        volumeReads += 1
        return volumes[device.uid]
    }
    func setVolume(_ value: Float, of device: OutputDevice) { volumes[device.uid] = value }
    func isMuted(_ device: OutputDevice) -> Bool? {
        muteReads += 1
        return mutes[device.uid]
    }
    func setMuted(_ muted: Bool, of device: OutputDevice) { mutes[device.uid] = muted }
    func observeDevices(_ handler: @escaping @MainActor () -> Void) -> AnyObject? { deviceChanges.add(handler) }
    func observeFormat(of device: OutputDevice, _ handler: @escaping @MainActor () -> Void) -> AnyObject? { formatChanges.add(handler) }
    func observeVolume(of device: OutputDevice, _ handler: @escaping @MainActor () -> Void) -> AnyObject? {
        // Like the real one: a volume that appears later isn't listened to.
        let hadVolume = volumes[device.uid] != nil
        return volumeChanges.add { [unowned self] in if hadVolume || mutes[device.uid] != nil { handler() } }
    }
}

@MainActor
final class FakeInputSource: InputDeviceSource {
    var list: [InputDevice] = []
    var currentID: AudioObjectID?
    var mutes: [String: Bool] = [:]
    let changes = ObserverList(), muteChanges = ObserverList()
    var rejectDefault = false, deferDefault = false, rejectMute = false, deferMute = false
    private(set) var writes: [AudioObjectID] = []
    private(set) var muteWrites = 0

    func devices() -> [InputDevice] { list }
    func defaultID() -> AudioObjectID? { currentID }
    func setDefault(_ device: InputDevice) throws {
        writes.append(device.objectID)
        if rejectDefault { throw CoreAudioError.noResponse }
        if !deferDefault { currentID = device.objectID }
        changes.fire()
    }
    func isMuted(_ device: InputDevice) -> Bool? { mutes[device.uid] }
    func setMuted(_ muted: Bool, of device: InputDevice) throws {
        muteWrites += 1
        if rejectMute { throw CoreAudioError.noResponse }
        if !deferMute { mutes[device.uid] = muted }
    }
    func observeDevices(_ handler: @escaping @MainActor () -> Void) -> AnyObject? { changes.add(handler) }
    func observeMute(of device: InputDevice, _ handler: @escaping @MainActor () -> Void) -> AnyObject? {
        muteChanges.add(handler)
    }
}

@MainActor
final class FakeAlertVolume: AlertVolumeControlling {
    var value: Float = 0.5
    var reads = 0, writes = 0
    func read() -> Float? { reads += 1; return value }
    func write(_ value: Float) { writes += 1; self.value = value }
}

@MainActor
final class FakeAccessibility: AccessibilityChecking {
    var trusted = false
    private(set) var checks = 0, requests = 0
    var isTrusted: Bool { checks += 1; return trusted }
    func request() { requests += 1 }
}

extension OutputDevice {
    static let speakers = OutputDevice(objectID: 10, uid: "speakers", name: "Speakers", transportType: 0)
    static let headphones = OutputDevice(objectID: 20, uid: "headphones", name: "Headphones", transportType: 0)
    static let monitor = OutputDevice(objectID: 30, uid: "monitor", name: "Monitor", transportType: 0)
    static let receiver = OutputDevice(objectID: 40, uid: "receiver", name: "HDMI receiver", transportType: 0, format: OutputFormat(streamChannelCounts: [8]))
}

/// Preferences that never touch the disk.
final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func data(forKey key: String) -> Data? { values[key] as? Data }
    override func dictionary(forKey key: String) -> [String: Any]? { values[key] as? [String: Any] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func removeObject(forKey key: String) { values[key] = nil }
}
