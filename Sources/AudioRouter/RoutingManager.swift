import CoreAudio
import Foundation
import OSLog

private let routingLog = Logger(subsystem: "dev.raidr.audiorouter", category: "Routing")

/// What is happening with an app that has a preference.
enum RouteState: Equatable {
    /// Playing through AudioRouter on the chosen device.
    case active(deviceUID: String)
    /// The route is there, but nothing has come through it since its tap was made again. Either
    /// the app is quiet, or the tap is still broken: macOS doesn't tell one from the other.
    case waitingForSound
    /// The chosen device has just gone. The app stays silent for a moment in case it's back.
    case reconnecting(name: String?)
    /// The chosen device isn't connected and the app plays somewhere else until it is.
    case deviceMissing(name: String?, substitute: Substitute)
    /// macOS hasn't granted audio recording, so the app is left alone.
    case needsPermission
    case failed(message: String)

    enum Substitute: Equatable {
        case systemDefault
        case device(name: String)
        case silence
    }
}

/// Keeps the audio routes matching what the user chose.
///
/// Everything goes through `reconcile()`: it compares preferences with the apps, devices and
/// permission that exist right now, and creates, rebuilds, pauses or removes routes to match.
/// Any change just triggers it again, so there is no separate path for "app relaunched",
/// "device unplugged" or "Mac woke up" that could be forgotten.
@MainActor
final class RoutingManager: ObservableObject {
    /// The app, the device it should play on, the device it plays on by itself if that one has
    /// more than two channels, the volume, and whether the device starts without waiting for a
    /// sound. Without a device, the route only silences the app.
    typealias RouteFactory = @MainActor (AudioProcess, OutputDevice?, OutputDevice?, Float, Bool) throws -> any AppRoute

    @Published private(set) var preferences: [String: AppPreference]
    /// Where apps play while their own device isn't connected.
    @Published private(set) var fallback: FallbackOutput
    @Published private(set) var states: [String: RouteState] = [:]
    @Published private(set) var permission: AudioCapturePermission.Status

    /// How long an app has to be quiet before its device is released. A running device keeps
    /// the Mac awake; stopping too eagerly would clip the start of the next sound.
    static let idleGrace: TimeInterval = 30
    /// A route whose device hasn't asked for audio after this long is not working.
    static let responseTimeout: TimeInterval = 3
    /// How often to check that a device that did respond is still asking for audio.
    static let stallCheckInterval: TimeInterval = 10
    static let retryDelays: [TimeInterval] = [1, 2, 5, 15, 30]
    /// While an app that has to be quiet can't be silenced, macOS may be playing it at full volume.
    /// So the first attempts are close together, the second one is immediate, and the last delay
    /// repeats for as long as it takes.
    static let silenceRetryDelays: [TimeInterval] = [0, 0.1, 0.25, 0.5, 1, 2, 5]
    /// Before macOS 26 taps recover by themselves, and making them again would only be a risk.
    nonisolated static let tapsLoseTheirPlace = ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion: 26, minorVersion: 0, patchVersion: 0))
    /// On macOS 26, if the app or the audio server freezes for a tenth of a second, the tap can lose
    /// its place: from then on it delivers silence, bits of sound, or a hole in every buffer or in some, until
    /// it's created again. macOS doesn't say so, and with the route running it's just a few numbers to look at.
    static let tapCheckInterval: TimeInterval = 1
    /// This many cuts between two looks is a broken tap. One can happen to anyone.
    nonisolated static let brokenTapCuts: UInt32 = 3
    /// In case the cut went unnoticed. Many apps keep playing silence during a pause, and making
    /// the tap again once doesn't hurt them.
    static let suspiciousSilence: TimeInterval = 10
    /// On macOS 26 a tap can also come back mute from a pause: 3 times out of 200 in a test. Starting
    /// its device again didn't help, making the whole route again always did. An app that has just
    /// resumed should be heard soon, but it may need a moment to load.
    static let resumeSilence: TimeInterval = 2
    /// Some apps really sound like that: a metronome, or anything chopped. Repairs of a tap that was
    /// heard are spaced out, and if it's chopped they end. After a pause they end as well, since the
    /// app may have nothing to play. Each time it resumes gives it one more.
    static let repairDelays: [TimeInterval] = [0, 5, 30]
    /// When nothing has come through the new tap, the app may be quiet, or the tap may have lost its
    /// place too, and nothing tells one from the other: if the app sounds again it can stay mute until
    /// the next attempt. They are counted apart, from zero in each silence, and the last delay repeats.
    /// Each one stops the device for a tenth of a second, maybe more with Bluetooth, and a sound that
    /// starts right then is clipped. So they aren't any closer, and an app that is quiet for hours
    /// gets only two more than with one every 30 s.
    static let unheardDelays: [TimeInterval] = [5, 10, 10, 30]
    /// Trouble this long after the last one is new.
    static let repairMemory: TimeInterval = 60
    static let permissionPollInterval: TimeInterval = 2
    static let missedWakeTimeout: TimeInterval = 10
    /// How long to wait in silence for a device that has just gone. Bluetooth headsets drop out
    /// for a second when they change mode, and that shouldn't reach the speakers.
    static let reconnectGrace: TimeInterval = 2
    /// Bluetooth, docks and monitors take a while to come back after sleep.
    static let wakeGrace: TimeInterval = 8
    /// How long a device has to stay connected before an app leaves its fallback for it, so a
    /// bad cable doesn't make the sound jump back and forth.
    static let settleTime: TimeInterval = 1
    /// Changes closer together than this are one drag of the slider.
    static let dragPause: TimeInterval = 1
    /// How long apps can take to follow the default output to another device.
    static let handoverTime: TimeInterval = 0.5
    /// Between the taps of apps that aren't playing, so that making a dozen of them when a device is
    /// turned down doesn't freeze its slider.
    static let preparationPause: TimeInterval = 0.05

    /// Everything a route is built around. A different value means it has to be rebuilt.
    private struct Signature: Equatable {
        var processObjectIDs: [AudioObjectID]
        var device: OutputDevice?
        var source: OutputDevice?
    }

    /// What AudioRouter should be doing with an app.
    private enum Decision {
        /// `appGain` is the app's own. The device's, if it has one, comes on top.
        case play(OutputDevice, appGain: Float, equalizer: [Float])
        case silence
        /// Nothing: macOS plays it as usual.
        case leave
    }

    /// A decision about an app that exists right now.
    private struct Target {
        let process: AudioProcess
        let signature: Signature
        let appGain: Float
        /// The app's volume and the device's together.
        let gain: Float
        /// The app itself has nothing to change: this is only because the device was turned down.
        let isForDevice: Bool
        let equalizerGains: [Float]
    }

    private struct ActiveRoute {
        let route: any AppRoute
        let signature: Signature
        /// As in the target it was last used for.
        var isForDevice = false
        /// Its audio objects can no longer be trusted, e.g. after sleep.
        var isStale = false
        var quietSince: TimeInterval?
        /// By when the device has to have asked for more audio. Only while the app plays: the
        /// device doesn't start until the tap gets a sound, and a short one can end before that.
        var responseCheck: (deadline: TimeInterval, callbacks: UInt32)?
        var hasResponded = false
        /// The cuts there had been when the app last sounded right.
        var knownCuts: UInt32 = 0
        /// What had sounded when a look took new cuts for known. The buffer that ends in a cut has
        /// sound in it too, so the app is only back if more buffers do.
        var soundsAtCut: UInt32?
        var lastSound: TimeInterval?
        /// The app is playing again after a pause and nothing has been heard since, not even
        /// through the routes made to fix it.
        var resume: Resume?
        /// Made because the tap of the one before lost its place, and nothing has come through it
        /// yet.
        var isRepair = false
        /// Repairs were forgotten when the app was heard through this one, and its first check for holes
        /// in every buffer isn't over.
        var isOnTrial = false
        /// There should be sound and there isn't, not even after making the tap again.
        var isMute = false

        var isWaitingForDevice: Bool { responseCheck != nil && !hasResponded }
    }

    /// What the route had counted when the app resumed.
    private struct Resume {
        /// Moves on until the device asks for audio: some take seconds to start.
        var since: TimeInterval
        var callbacks: UInt32 = 0
        var sounds: UInt32 = 0
    }

    private struct Failure {
        let signature: Signature
        var attempts: Int
        /// nil once it has given up.
        var retryAt: TimeInterval?
        let message: String
        /// Devices that were tried in its place and didn't work either. Never the silence, which is
        /// all there is between an app that was turned down and full volume.
        var uselessSubstitutes: [Signature] = []
    }

    /// An app that has to be quiet and couldn't be silenced yet. Unlike a device, this never gives up.
    private struct SilenceFailure {
        let signature: Signature
        var attempts = 0
        var retryAt: TimeInterval = 0
        var message = ""
    }

    private struct Repairs {
        /// How many in a row were no use, for a tap that was heard or after a pause.
        var count = 0
        /// How many were forgotten when the app was heard again. If the first check for holes finds them,
        /// however long it takes, the last repair was no use either. Holes in only some buffers can take
        /// many seconds to find, so for them it lasts as long as the memory of any trouble. It has its own
        /// time, because a long silence is trouble too.
        var forgiven = 0
        var forgivenAt: TimeInterval = 0
        /// How many more were made in this silence, with nothing heard since the one before.
        var unheard = 0
        var lastRepair: TimeInterval = 0
        var lastTrouble: TimeInterval
    }

    private let store: AppPreferenceStore
    private let permissionProvider: any PermissionProviding
    private let scheduler: any Scheduling
    private let repairsTaps: Bool
    private let makeRoute: RouteFactory

    private var processes: [AudioProcess] = []
    private var devices: [OutputDevice] = []
    private var defaultDeviceUID: String?
    private var alertDeviceUID: String?
    /// The volume of the devices AudioRouter turns down itself, because they can't. Never 1.
    private var deviceGains: [String: Float] = [:]
    private var lastDeviceGainChange: TimeInterval = 0
    /// The devices connected last time, to notice which ones come and go. nil until the first list.
    private var connectedUIDs: Set<String>?
    /// The ones there were when the Mac went to sleep, until it really wakes up.
    private var connectedBeforeSleep: Set<String>?
    /// Devices that have just gone, and until when to wait for them in silence.
    private var holdUntil: [String: TimeInterval] = [:]
    /// Devices that have just come back, and when they can be trusted.
    private var settledAt: [String: TimeInterval] = [:]
    /// The device each app plays on by itself, if last seen on one other than the default.
    private var ownOutputs: [String: AudioObjectID] = [:]
    /// The devices that were the default a moment ago, and until when an app that is still on one
    /// may just be on its way to the new one.
    private var handover: (from: Set<AudioObjectID>, until: TimeInterval)?
    /// The apps in that situation.
    private var movingApps: Set<String> = []
    /// The volume each app had before the current drag of its slider.
    private var volumesBeforeDrag: [String: (volume: Float, lastChange: TimeInterval)] = [:]
    private var routes: [String: ActiveRoute] = [:]
    private var failures: [String: Failure] = [:]
    private var silenceFailures: [String: SilenceFailure] = [:]
    private var repairs: [String: Repairs] = [:]
    private var isAsleep = false
    private var isRequestingPermission = false
    private var nextCheck: ScheduledAction?
    private var nextTapCheck: ScheduledAction?

    init(store: AppPreferenceStore = AppPreferenceStore(),
         permission: any PermissionProviding = SystemAudioCapturePermission(),
         scheduler: any Scheduling = SystemScheduler(),
         repairsTaps: Bool = RoutingManager.tapsLoseTheirPlace,
         makeRoute: @escaping RouteFactory = { try ProcessRouter(process: $0, outputDevice: $1, source: $2, gain: $3, startsAtOnce: $4) }) {
        self.store = store
        permissionProvider = permission
        self.scheduler = scheduler
        self.repairsTaps = repairsTaps
        self.makeRoute = makeRoute
        preferences = store.load()
        fallback = store.loadFallback()
        self.permission = permission.status
    }

    // MARK: Inputs

    func update(processes: [AudioProcess]) {
        self.processes = processes
        noteOwnOutputs()
        reconcile()
    }

    /// `deviceGains` has the devices whose volume is up to AudioRouter and isn't at 100%.
    func update(devices: [OutputDevice], defaultDeviceUID: String?, alertDeviceUID: String? = nil, deviceGains: [String: Float] = [:]) {
        if defaultDeviceUID != self.defaultDeviceUID, let old = defaultDevice {
            let earlier = handover.flatMap { $0.until > scheduler.now ? $0.from : nil } ?? []
            handover = (earlier.union([old.objectID]), scheduler.now + Self.handoverTime)
        }
        if deviceGains != self.deviceGains { lastDeviceGainChange = scheduler.now }
        self.deviceGains = deviceGains
        self.devices = devices
        self.defaultDeviceUID = defaultDeviceUID
        self.alertDeviceUID = alertDeviceUID
        // While asleep devices go and come back as they please. What matters is what's there on waking.
        if !isAsleep { noteConnections(grace: Self.reconnectGrace) }
        noteOwnOutputs()
        reconcile()
        if !deviceGains.isEmpty { requestPermissionIfRoutesNeedIt() }
    }

    private func noteConnections(grace: TimeInterval) {
        let current = Set(devices.map(\.uid)), now = scheduler.now
        defer { connectedUIDs = current }
        guard let previous = connectedUIDs else { return }
        for uid in previous.subtracting(current) {
            // If it was gone a moment ago too, the app is still on its fallback. Let it be.
            let wasSettling = settledAt.removeValue(forKey: uid).map { $0 > now } ?? false
            if !wasSettling { holdUntil[uid] = now + grace }
        }
        for uid in current.subtracting(previous) {
            let isWaiting = holdUntil.removeValue(forKey: uid).map { $0 > now } ?? false
            if !isWaiting { settledAt[uid] = now + Self.settleTime }
        }
    }

    /// A paused app isn't on any device, so remember. Rebuilding its route when it pauses, and
    /// again when it resumes, would cut the start of the sound.
    private func noteOwnOutputs() {
        let known = Set(processes.map(\.id))
        ownOutputs = ownOutputs.filter { known.contains($0.key) }
        movingApps = []
        if let handover, scheduler.now >= handover.until { self.handover = nil }
        for process in processes where !process.outputDeviceIDs.isEmpty {
            let isOnDefault = process.outputDeviceIDs == [usualDevice(of: process)?.objectID]
            // It was following the default, and hasn't had time to get to the new one.
            if !isOnDefault, ownOutputs[process.id] == nil, let handover, process.outputDeviceIDs.contains(where: handover.from.contains) {
                movingApps.insert(process.id)
                continue
            }
            // With several at once there's no single one to listen to.
            ownOutputs[process.id] = isOnDefault ? nil : process.outputDeviceIDs.count == 1 ? process.outputDeviceIDs[0] : .unknown
        }
    }

    /// Where macOS plays an app if it's let go. nil if that's nowhere, or several places at once.
    private func ownDevice(of id: String) -> OutputDevice? {
        if let own = ownOutputs[id] { return devices.first { $0.objectID == own } }
        return processes.first { $0.id == id }.map(usualDevice) ?? defaultDevice
    }

    /// The same, for an app that needs a route anyway. Changing its volume doesn't move it.
    private func homeDevice(of id: String) -> OutputDevice? { ownDevice(of: id) ?? defaultDevice }

    private func usualDevice(of process: AudioProcess) -> OutputDevice? {
        process.playsAlerts ? device(alertDeviceUID) ?? defaultDevice : defaultDevice
    }

    private func source(of process: AudioProcess) -> OutputDevice? {
        guard let device = ownDevice(of: process.id), device.format.channelCount > 2 else { return nil }
        return device
    }

    func systemWillSleep() {
        isAsleep = true
        nextTapCheck = nil
        // Kept if there's one: a wake in the background can be followed by more sleep.
        connectedBeforeSleep = connectedBeforeSleep ?? connectedUIDs
        for active in routes.values { active.route.suspend() }
        // Timers don't advance during sleep. If this one fires, either the wake notification got
        // lost, and without this the routed apps would stay silent, or the Mac is awake in the
        // background with its lid closed, and the real notification is still to come.
        nextCheck = scheduler.schedule(after: Self.missedWakeTimeout) { [weak self] in self?.resume() }
    }

    func systemDidWake() {
        // Whatever happened to the devices in the meantime counts as happening now: the wait for
        // the ones that are missing starts when there's someone to hear the result.
        if let connectedBeforeSleep { connectedUIDs = connectedBeforeSleep }
        connectedBeforeSleep = nil
        resume()
    }

    /// Audio objects can be stale after sleep, so every route is built again.
    private func resume() {
        isAsleep = false
        for id in Array(routes.keys) {
            routes[id]?.isStale = true
            routes[id]?.isRepair = false // The devices may not be working any more.
            routes[id]?.resume = nil
        }
        failures = [:]
        silenceFailures = [:]
        repairs = [:]
        noteConnections(grace: Self.wakeGrace)
        reconcile()
    }

    /// Hands every app's audio back to macOS. For quitting.
    func shutDown() {
        nextCheck = nil
        nextTapCheck = nil
        for id in Array(routes.keys) { removeRoute(id) }
    }

    // MARK: User actions

    func preference(for id: String) -> AppPreference { preferences[id] ?? AppPreference() }

    /// nil follows the system's default output. Either way the app keeps its volume.
    func setDevice(_ device: OutputDevice?, for id: String) {
        // A choice made by hand deserves a fresh attempt, right now.
        forgetFailures(id)
        if let device { settledAt[device.uid] = nil }
        var preference = preference(for: id)
        preference.deviceUID = device?.uid
        preference.deviceName = device?.name
        setPreference(preference, for: id)
    }

    /// Brings back saved choices. Apps that aren't among them keep theirs, and one saved at its
    /// defaults goes back to them. By hand, a device that has just connected is used right away.
    func apply(_ saved: [String: AppPreference], byHand: Bool) {
        var updated = preferences
        for (id, choice) in saved {
            forgetFailures(id)
            if byHand, let uid = choice.deviceUID { settledAt[uid] = nil }
            volumesBeforeDrag[id] = nil
            let current = preference(for: id)
            var preference = choice
            preference.appName = current.appName ?? choice.appName
            preference.isPinned = current.isPinned || choice.isPinned
            updated[id] = preference.isDefault ? nil : preference
        }
        preferences = updated
        store.save(preferences)
        reconcile()
        requestPermissionIfRoutesNeedIt()
    }

    func setFallback(_ fallback: FallbackOutput) {
        guard fallback != self.fallback else { return }
        self.fallback = fallback
        store.saveFallback(fallback)
        reconcile()
    }

    /// Lists an app that isn't playing, so it can be set up in advance.
    func add(_ id: String, name: String) {
        var preference = preference(for: id)
        preference.appName = name
        preference.isPinned = true
        setPreference(preference, for: id)
    }

    /// Forgets everything about an app and hands it back to macOS.
    func forget(_ id: String) {
        forgetFailures(id)
        preferences[id] = nil
        store.save(preferences)
        reconcile()
    }

    /// Tries a route that gave up again.
    func retry(_ id: String) {
        forgetFailures(id)
        reconcile()
    }

    private func forgetFailures(_ id: String) {
        failures[id] = nil
        silenceFailures[id] = nil
        repairs[id] = nil
    }

    func setVolume(_ volume: Float, for id: String) {
        var preference = preference(for: id)
        let now = scheduler.now
        var before = volumesBeforeDrag[id] ?? (preference.volume, now)
        if now - before.lastChange > Self.dragPause { before.volume = preference.volume }
        volumesBeforeDrag[id] = (before.volume, now)
        // Down to zero is the same as muting, so unmuting goes back to where the volume was.
        preference.isMuted = volume <= 0
        preference.volume = volume > 0 ? volume : before.volume
        setPreference(preference, for: id)
    }

    func toggleMute(for id: String) {
        var preference = preference(for: id)
        if preference.gain > 0 {
            preference.isMuted = true
        } else {
            preference.isMuted = false
            if preference.volume <= 0 { preference.volume = 1 } // Saved by an earlier version.
        }
        setPreference(preference, for: id)
    }

    func setEqualizer(_ equalizer: EqualizerSettings, for id: String) {
        var preference = preference(for: id)
        guard equalizer != preference.equalizer else { return }
        preference.equalizer = equalizer
        setPreference(preference, for: id)
    }

    private func setPreference(_ preference: AppPreference, for id: String) {
        var preference = preference
        if let process = processes.first(where: { $0.id == id }) { preference.appName = process.name }
        preferences[id] = preference.isDefault ? nil : preference
        store.save(preferences)
        reconcile()
        requestPermissionIfRoutesNeedIt()
    }

    /// Someone with saved routes already decided to use the permission, so ask right away.
    /// Everyone else is asked when they route their first app and can see why.
    func requestPermissionIfRoutesNeedIt() {
        guard permission == .notDetermined else { return }
        if !deviceGains.isEmpty || preferences.values.contains(where: \.needsRoute) { requestPermission() }
    }

    func requestPermission() {
        guard !isRequestingPermission else { return }
        isRequestingPermission = true
        permissionProvider.request { [weak self] in
            self?.isRequestingPermission = false
            self?.reconcile()
        }
    }

    func refreshPermission() { reconcile() }

    /// Current level for the meter. Read straight from the route, on purpose not published:
    /// publishing it would redraw the whole panel many times per second.
    func meterSample(for id: String) -> (peak: Float, callbacks: UInt32)? {
        guard let active = routes[id], !active.isStale, active.route.isRunning else { return nil }
        return (active.route.level, active.route.callbackCount)
    }

    // MARK: Reconciling

    var canCapture: Bool { permission == .authorized || permission == .unavailable }

    func reconcile() {
        guard !isAsleep else { return }
        let status = permissionProvider.status
        if status != permission { permission = status }

        var newStates: [String: RouteState] = [:]
        var wanted: [String: Target] = [:]

        for (id, preference) in preferences {
            let (decision, state) = resolve(preference, for: id)
            newStates[id] = state
            guard let process = processes.first(where: { $0.id == id }) else { continue }
            switch decision {
            case .leave: continue
            case .play(let device, let appGain, let equalizer):
                wanted[id] = target(process, device, appGain: appGain, equalizer: equalizer,
                                    isForDevice: preference.deviceUID == nil && appGain == 1 && equalizer == EqualizerSettings.flat)
            case .silence: wanted[id] = target(process, nil, appGain: 0)
            }
            if !canCapture {
                wanted[id] = nil
                newStates[id] = .needsPermission
            }
        }
        // A device that was turned down turns down every app on it, not only the ones someone set up.
        // They get their taps before they play, or each sound would start at full volume. Not the
        // background services: there are dozens, and most never play anything. Only the one for
        // alerts, which are so short that they'd be over before they were turned down.
        if canCapture {
            for process in processes where preferences[process.id] == nil
                && (process.kind == .app || process.playsAlerts || process.isRunningAudio || routes[process.id] != nil) {
                guard case .play(let device, let appGain, _) = follow(process.id, appGain: 1, equalizer: EqualizerSettings.flat) else { continue }
                wanted[process.id] = target(process, device, appGain: appGain, isForDevice: true)
            }
        }
        // An app that is leaving a device that was turned down stays in its route until it gets to
        // the new one. Let go before that, it would be heard at full volume on the old one.
        let leaving = Set(routes.filter { wanted[$0.key] == nil && $0.value.isForDevice && movingApps.contains($0.key) }.keys)
        // An app back at 100% and without equalizer where macOS plays it doesn't need a route, but
        // dropping it in the middle of a sound would be heard, e.g. every time the slider goes past 100%.
        // It makes no difference if it's only there because the device chosen for it isn't connected.
        if canCapture {
            for (id, active) in routes where wanted[id] == nil && !leaving.contains(id) {
                // A device can't go past 100%, so its routes only wait for the end of the drag.
                if active.isForDevice, scheduler.now >= lastDeviceGainChange + Self.dragPause { continue }
                guard let device = active.isForDevice ? ownDevice(of: id) : homeDevice(of: id), active.signature.device == device,
                      let process = processes.first(where: { $0.id == id }), process.isRunningAudio
                else { continue }
                wanted[id] = target(process, device, appGain: 1, isForDevice: active.isForDevice)
            }
        }

        for id in Array(routes.keys) where wanted[id] == nil && !leaving.contains(id) { removeRoute(id) }
        failures = failures.filter { wanted[$0.key] != nil }
        silenceFailures = silenceFailures.filter { wanted[$0.key] != nil }
        repairs = repairs.filter { wanted[$0.key] != nil }

        var hasPrepared = false, hasMoreToPrepare = false
        for (id, target) in wanted.sorted(by: { $0.value.process.isRunningAudio && !$1.value.process.isRunningAudio }) {
            if target.isForDevice, !target.process.isRunningAudio, failures[id] == nil,
               routes[id].map({ $0.signature != target.signature || $0.isStale }) ?? true {
                guard !hasPrepared else {
                    hasMoreToPrepare = true
                    continue
                }
                hasPrepared = true
            }
            defer { routes[id]?.isForDevice = target.isForDevice }
            guard target.signature.device != nil else {
                failures[id] = nil
                silence(id: id, target)
                // With the route it had holding the app back, there's nothing to report.
                if routes[id] == nil, let failure = silenceFailures[id] { newStates[id] = .failed(message: failure.message) }
                continue
            }
            if let failure = failures[id], failure.signature != target.signature { failures[id] = nil }

            if failures[id].map({ $0.retryAt.map { scheduler.now >= $0 } ?? false }) ?? true {
                do {
                    try maintainRoute(id: id, target)
                } catch {
                    recordFailure(id: id, signature: target.signature, error: error)
                    substituteRoute(id: id, for: target)
                }
            } else {
                substituteRoute(id: id, for: target)
            }

            // Once a retry gets a route going, its failure only counts until the device answers.
            let isWorking = routes[id].map { $0.signature == target.signature && !$0.isStale && !$0.isWaitingForDevice } ?? false
            let isMute = target.process.isRunningAudio && routes[id]?.isMute == true
            if let failure = failures[id], !isWorking {
                newStates[id] = .failed(message: failure.message)
            } else if newStates[id] == nil, let device = target.signature.device, preferences[id] != nil {
                newStates[id] = isMute ? .waitingForSound : .active(deviceUID: device.uid)
            }
        }

        if newStates != states { states = newStates }
        scheduleNextCheck(hasMoreToPrepare: hasMoreToPrepare)
        scheduleTapCheck()
    }

    // MARK: Broken taps

    /// Only while an app plays through a route. Rescheduling on every change would put it off.
    private func scheduleTapCheck() {
        guard repairsTaps, routes.contains(where: { isAudible($0.key, $0.value) }) else { return nextTapCheck = nil }
        guard nextTapCheck == nil else { return }
        nextTapCheck = scheduler.schedule(after: Self.tapCheckInterval) { [weak self] in
            self?.nextTapCheck = nil
            self?.checkTaps()
            self?.scheduleTapCheck()
        }
    }

    private func isAudible(_ id: String, _ active: ActiveRoute) -> Bool {
        !active.isStale && active.route.isRunning && processes.contains { $0.id == id && $0.isRunningAudio }
    }

    private func checkTaps() {
        var needsReconciling = false
        for (id, active) in routes where isAudible(id, active) {
            let route = active.route, now = scheduler.now
            let holeChecks = route.holeCheckCount // Before the cuts, that include what it found.
            // Read before the level: a cut that comes in between is left for the next look.
            let cutCount = route.cutCount
            var cuts = cutCount &- active.knownCuts
            // Known, but with nothing heard since. One more buffer, because the look may have come
            // before the end of the one with the cut.
            if cuts == 0, let sounds = active.soundsAtCut, route.soundCount &- sounds <= 1 { cuts = 1 }
            let isSounding = route.level > AudioRenderer.inaudible
            if isSounding { routes[id]?.lastSound = now }

            var isMuteSinceResume = false
            if let resume = active.resume {
                if route.soundCount != resume.sounds {
                    routes[id]?.resume = nil
                } else if route.callbackCount == resume.callbacks {
                    routes[id]?.resume?.since = now
                    continue // Until the first callback, only the response check can judge the device.
                } else {
                    isMuteSinceResume = now - resume.since >= Self.resumeSilence
                }
            }

            // The app may still be frozen, or the new tap may have lost its place as well.
            let isUnheard = active.isRepair && !route.hasSounded
            if active.isRepair, !isUnheard {
                routes[id]?.isRepair = false
                if cutCount == 0, var history = repairs[id], history.count > 0 { // It was worth it.
                    (history.forgiven, history.forgivenAt, history.count) = (history.count, now, 0)
                    repairs[id] = history
                    routes[id]?.isOnTrial = true
                }
            }
            if !isUnheard { repairs[id]?.unheard = 0 }
            defer { if holeChecks > 0 { routes[id]?.isOnTrial = false } }
            let isSilent = isUnheard || route.isSilent
            let isLongSilence = isUnheard || isMuteSinceResume || active.lastSound.map { now - $0 >= Self.suspiciousSilence } ?? false
            var isMute = false
            defer {
                if isMute != active.isMute {
                    routes[id]?.isMute = isMute
                    needsReconciling = true // To say so, or to stop saying it.
                }
            }
            guard isSilent ? cuts > 0 || isLongSilence : cuts >= Self.brokenTapCuts else {
                // Right after a cut it's too soon to tell. It counts until the sound is back.
                if isSounding {
                    routes[id]?.knownCuts = cutCount
                    routes[id]?.soundsAtCut = cuts > 0 ? route.soundCount : nil
                }
                continue
            }

            var history = repairs[id] ?? Repairs(lastTrouble: now)
            if now - history.lastTrouble > Self.repairMemory { history.count = 0 }
            if now - history.forgivenAt > Self.repairMemory { history.forgiven = 0 }
            history.lastTrouble = now
            if !isSilent, active.isOnTrial || route.scatteredHoleCount > 0 {
                history.count = max(history.count, history.forgiven)
                history.forgiven = 0
            }
            let canGoOn = isSilent && routes[id]?.resume == nil
            let isWorthIt = canGoOn || history.count < Self.repairDelays.count
            // An app that keeps going silent, like one that beeps, has shown that it sounds like that.
            let isUnheardRetry = isUnheard && canGoOn && history.count < Self.repairDelays.count
            let delay = isUnheardRetry ? Self.unheardDelays[min(history.unheard, Self.unheardDelays.count - 1)]
                : Self.repairDelays[min(history.count, Self.repairDelays.count - 1)]
            let isDue = now >= history.lastRepair + delay
            isMute = isSilent && (isUnheard || !isDue || !isWorthIt)
            if isWorthIt, isDue {
                if isUnheardRetry { history.unheard += 1 } else { history.count += 1 }
                history.lastRepair = now
                routes[id]?.isStale = true
                routes[id]?.isRepair = true
                needsReconciling = true
                routingLog.notice("the tap for \(id, privacy: .private) lost its place, making it again (\(cuts, privacy: .public) cuts, attempt \(history.count + history.unheard, privacy: .public))")
            } else if !isSilent {
                routes[id]?.knownCuts = cutCount
                routes[id]?.soundsAtCut = route.soundCount
            }
            repairs[id] = history
        }
        if needsReconciling { reconcile() }
    }

    private func target(_ process: AudioProcess, _ device: OutputDevice?, appGain: Float, equalizer: [Float] = EqualizerSettings.flat,
                        isForDevice: Bool = false) -> Target {
        let signature = Signature(processObjectIDs: process.objectIDs, device: device, source: device == nil ? nil : source(of: process))
        return Target(process: process, signature: signature, appGain: appGain, gain: appGain * gain(of: device), isForDevice: isForDevice,
                      equalizerGains: equalizer)
    }

    private var defaultDevice: OutputDevice? { device(defaultDeviceUID) }
    private func device(_ uid: String?) -> OutputDevice? { devices.first { $0.uid == uid } }
    private func gain(of device: OutputDevice?) -> Float { device.flatMap { deviceGains[$0.uid] } ?? 1 }

    private func resolve(_ preference: AppPreference, for id: String) -> (decision: Decision, state: RouteState?) {
        let equalizer = preference.equalizer.activeGains
        guard let uid = preference.deviceUID else { return (follow(id, appGain: preference.gain, equalizer: equalizer), nil) }

        let now = scheduler.now, name = preference.deviceName
        if let device = device(uid), settledAt[uid].map({ $0 <= now }) ?? true {
            return (.play(device, appGain: preference.gain, equalizer: equalizer), nil)
        }
        if let deadline = holdUntil[uid], deadline > now { return (.silence, .reconnecting(name: name)) }

        // Keep the app's volume: jumping from 20% in headphones to 100% on speakers is the worst
        // way to find out they're gone. A boost was meant for the missing device only.
        let gain = min(preference.gain, 1)
        switch fallback {
        case .silence:
            return (.silence, .deviceMissing(name: name, substitute: .silence))
        case .device(let fallbackUID, _):
            if let device = device(fallbackUID) {
                return (.play(device, appGain: gain, equalizer: equalizer), .deviceMissing(name: name, substitute: .device(name: device.name)))
            }
        case .systemDefault: break
        }
        return (follow(id, appGain: gain, equalizer: equalizer), .deviceMissing(name: name, substitute: .systemDefault))
    }

    /// macOS already plays every app on the default output, or on the one it picked itself. A route
    /// is only needed to change its volume or equalize it.
    private func follow(_ id: String, appGain: Float, equalizer: [Float]) -> Decision {
        guard appGain != 1 || equalizer != EqualizerSettings.flat else {
            // Unless the device can't be turned down any other way. The app may have picked it itself.
            guard let device = ownDevice(of: id), gain(of: device) != 1 else { return .leave }
            return .play(device, appGain: 1, equalizer: equalizer)
        }
        // For an instant after the default device is unplugged there's no default. Letting go of
        // the app then would play it at full volume on whatever macOS picks next.
        guard let device = homeDevice(of: id) else { return .silence }
        return .play(device, appGain: appGain, equalizer: equalizer)
    }

    /// Where an app plays while its device is there but doesn't work: the same as if it wasn't.
    /// An app that was turned down or muted must not end up at full volume, so letting go of it
    /// is only an option if nothing turns it down where macOS would play it.
    private func substitutes(id: String, for target: Target) -> [Target] {
        let failed = target.signature.device, appGain = min(target.appGain, 1)
        let silence = self.target(target.process, nil, appGain: 0, isForDevice: target.isForDevice)
        guard failed != nil else { return [] }
        guard target.gain > 0 else { return [silence] }
        let isTurnedDown = appGain * gain(of: ownDevice(of: id)) < 1

        var others: [OutputDevice] = []
        if preferences[id]?.deviceUID != nil {
            switch fallback {
            case .silence: return [silence]
            case .device(let uid, _): others = [device(uid)].compactMap { $0 }
            case .systemDefault: break
            }
        }
        // Where it would go without that device. An app that picked its device itself, or that follows
        // the default one, has nowhere else: another device could be at any volume.
        let equalizer = target.equalizerGains
        if isTurnedDown || equalizer != EqualizerSettings.flat, preferences[id]?.deviceUID != nil,
           case .play(let device, _, _) = follow(id, appGain: appGain, equalizer: equalizer) { others.append(device) }
        return others.filter { $0 != failed }
            .map { self.target(target.process, $0, appGain: appGain, equalizer: equalizer, isForDevice: target.isForDevice) }
            + (isTurnedDown ? [silence] : [])
    }

    private func substituteRoute(id: String, for target: Target) {
        // A quieter app would otherwise play through an explicit route to the default output.
        if let active = routes[id], active.isRepair, active.resume != nil,
           active.signature.device?.uid == target.signature.device?.uid, failures[id]?.retryAt != nil { return hold(id) }
        for substitute in substitutes(id: id, for: target) where failures[id]?.uselessSubstitutes.contains(substitute.signature) != true {
            // Always the last one: letting go of the app is not an option after it.
            guard substitute.signature.device != nil else { return silence(id: id, substitute) }
            do { return try maintainRoute(id: id, substitute) } catch {
                failures[id]?.uselessSubstitutes.append(substitute.signature)
                routingLog.error("substitute for \(id, privacy: .private) failed: \(error, privacy: .public)")
            }
        }
        // Only letting go of the app is left. If this was a repair, the route there is keeps it off
        // the default output, so do that only when there are no more attempts.
        if routes[id]?.isRepair == true, failures[id]?.retryAt != nil { return hold(id) }
        removeRoute(id)
    }

    /// Keeps an app quiet, trying again until it works.
    private func silence(id: String, _ target: Target) {
        var failure = silenceFailures[id] ?? SilenceFailure(signature: target.signature)
        // More processes of the app may be playing now, so what failed before says nothing.
        if failure.signature != target.signature { failure = SilenceFailure(signature: target.signature) }

        while scheduler.now >= failure.retryAt {
            do {
                try maintainRoute(id: id, target)
                return silenceFailures[id] = nil
            } catch {
                failure.message = error.localizedDescription
                failure.retryAt = scheduler.now + Self.silenceRetryDelays[min(failure.attempts, Self.silenceRetryDelays.count - 1)]
                failure.attempts += 1
                silenceFailures[id] = failure
                routingLog.error("silencing \(id, privacy: .private) failed (attempt \(failure.attempts, privacy: .public)): \(error, privacy: .public)")
            }
        }
        hold(id)
    }

    /// A route silences the app even without playing it anywhere. If there is one, whatever its
    /// device, it's worth keeping until it can be replaced, but not to be used again.
    private func hold(_ id: String) {
        guard var held = routes[id] else { return }
        held.route.suspend()
        held.isStale = true
        held.responseCheck = nil
        held.quietSince = nil
        routes[id] = held
    }

    private func maintainRoute(id: String, _ target: Target) throws {
        let now = scheduler.now
        var replace = routes[id].map { $0.signature != target.signature || $0.isStale } ?? true
        if var active = routes[id] {
            // A helper can join on resume. Record the old tap's sound before replacing it.
            if target.process.isRunningAudio, !active.isStale, active.signature.device?.uid == target.signature.device?.uid,
               active.quietSince != nil || !active.route.isRunning {
                noteResume(id, &active)
                routes[id] = active
            }
            let idle = !target.process.isRunningAudio && active.quietSince.map { now - $0 >= Self.idleGrace } == true
            if replace || idle {
                active.route.suspend()
                routes[id]?.quietSince = nil
                // A failed stop leaves the IOProc in an unknown state, even if making its replacement fails.
                if active.route.isRunning {
                    routes[id]?.isStale = true
                    replace = true
                }
            }
        }
        if replace {
            // The old route keeps the app silenced until the new one takes over, so nothing
            // slips out of the default output in between.
            let old = routes[id]
            // Usually the device waits for the app's first sound. After a repair there may be none
            // for a long time, with the app frozen or quiet, and a device that doesn't work would
            // look the same. Started at once, it has to answer in time whatever the app does.
            let new = try makeRoute(target.process, target.signature.device, target.signature.source, target.gain, repairs[id] != nil)
            var active = ActiveRoute(route: new, signature: target.signature)
            if let old, old.signature.device?.uid != target.signature.device?.uid { repairs[id]?.forgiven = 0 }
            if let old, old.signature.device?.uid == target.signature.device?.uid {
                active.isRepair = old.isRepair
                active.isMute = old.isMute
                active.isOnTrial = old.isOnTrial && !old.isRepair // Made again for something else.
                active.resume = old.resume.map { _ in Resume(since: now) }
            }
            routes[id] = active
            old?.route.stop()
        }
        guard var active = routes[id] else { return }
        defer { routes[id] = active }
        guard target.signature.device != nil else { return deviceResponded(id, &active) } // Silencing needs nothing else.
        if active.route.gain != target.gain { active.route.gain = target.gain }
        if active.route.equalizerGains != target.equalizerGains { active.route.equalizerGains = target.equalizerGains }

        if let check = active.responseCheck, active.route.callbackCount != check.callbacks { deviceResponded(id, &active) }

        if target.process.isRunningAudio {
            active.quietSince = nil
            if !active.route.isRunning {
                let callbacks = active.route.callbackCount
                try active.route.start()
                active.hasResponded = false
                active.responseCheck = (now + Self.responseTimeout, callbacks)
            } else if let check = active.responseCheck, now < check.deadline {
                // Still time.
            } else {
                let callbacks = active.route.callbackCount
                if let check = active.responseCheck, callbacks == check.callbacks { throw CoreAudioError.noResponse }
                active.responseCheck = (now + (active.hasResponded ? Self.stallCheckInterval : Self.responseTimeout), callbacks)
            }
        } else if active.route.isRunning {
            active.responseCheck = nil
            active.lastSound = nil
            active.quietSince = active.quietSince ?? now
        }
    }

    /// Only an app that was heard before is expected to be heard again.
    private func noteResume(_ id: String, _ active: inout ActiveRoute) {
        guard active.route.hasSounded || active.resume != nil else { return }
        active.resume = Resume(since: scheduler.now, callbacks: active.route.callbackCount, sounds: active.route.soundCount)
        // The pause explains any cut before it, and a tap that comes back mute is found anyway.
        active.knownCuts = active.route.cutCount
        active.soundsAtCut = nil
        if var history = repairs[id] {
            history.count = min(history.count, Self.repairDelays.count - 1)
            history.forgiven = min(history.forgiven, Self.repairDelays.count - 1)
            repairs[id] = history
        }
    }

    private func deviceResponded(_ id: String, _ active: inout ActiveRoute) {
        active.hasResponded = true
        if failures[id]?.signature == active.signature { failures[id] = nil }
    }

    private func removeRoute(_ id: String) {
        routes.removeValue(forKey: id)?.route.stop()
    }

    private func recordFailure(id: String, signature: Signature, error: any Error) {
        let attempts = (failures[id]?.attempts ?? 0) + 1
        let delay = attempts <= Self.retryDelays.count ? Self.retryDelays[attempts - 1] : nil
        failures[id] = Failure(
            signature: signature,
            attempts: attempts,
            retryAt: delay.map { scheduler.now + $0 },
            message: error.localizedDescription,
            uselessSubstitutes: failures[id]?.uselessSubstitutes ?? []
        )
        let detail = (error as? CoreAudioError)?.logDescription ?? "\(error)"
        routingLog.error("route for \(id, privacy: .private) failed (attempt \(attempts, privacy: .public)): \(detail, privacy: .public)")
    }

    private func scheduleNextCheck(hasMoreToPrepare: Bool) {
        let retries = failures.values.compactMap(\.retryAt) + silenceFailures.values.map(\.retryAt)
        var deadlines = retries.filter { $0 > scheduler.now }
        for active in routes.values {
            if let quietSince = active.quietSince { deadlines.append(quietSince + Self.idleGrace) }
            if let check = active.responseCheck { deadlines.append(check.deadline) }
        }
        // There's no notification for permission changes, so look while something needs it.
        if states.values.contains(.needsPermission) || !canCapture && !deviceGains.isEmpty { deadlines.append(scheduler.now + Self.permissionPollInterval) }

        if hasMoreToPrepare { deadlines.append(scheduler.now + Self.preparationPause) }
        if let handover, !movingApps.isEmpty { deadlines.append(handover.until) }
        if routes.values.contains(where: \.isForDevice) {
            deadlines += [lastDeviceGainChange + Self.dragPause].filter { $0 > scheduler.now }
        }

        let chosen = Set(preferences.values.compactMap(\.deviceUID))
        for times in [holdUntil, settledAt] {
            deadlines += times.filter { $0.value > scheduler.now && chosen.contains($0.key) }.values
        }

        guard let next = deadlines.min() else { return nextCheck = nil }
        nextCheck = scheduler.schedule(after: max(0.05, next - scheduler.now)) { [weak self] in
            self?.noteOwnOutputs()
            self?.reconcile()
        }
    }
}
