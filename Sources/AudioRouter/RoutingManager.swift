import CoreAudio
import Foundation
import OSLog

private let routingLog = Logger(subsystem: "dev.raidr.audiorouter", category: "Routing")

/// What is happening with an app that has a preference.
enum RouteState: Equatable {
    /// Playing through AudioRouter on the chosen device.
    case active(deviceUID: String)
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
    /// Without a device, the route only silences the app.
    typealias RouteFactory = @MainActor (AudioProcess, OutputDevice?, Float) throws -> any AppRoute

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
    static let retryDelays: [TimeInterval] = [1, 2, 5, 15, 30]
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

    /// Everything a route is built around. A different value means it has to be rebuilt.
    private struct Signature: Equatable {
        var processObjectIDs: [AudioObjectID]
        var device: OutputDevice?
    }

    /// What AudioRouter should be doing with an app.
    private enum Target {
        case play(OutputDevice, gain: Float)
        case silence
        /// Nothing: macOS plays it as usual.
        case leave
    }

    private struct ActiveRoute {
        let route: any AppRoute
        let signature: Signature
        /// Built before the Mac slept, so its audio objects can't be trusted.
        var isStale = false
        var quietSince: TimeInterval?
        /// Set while waiting for the first callback after starting the device.
        var responseCheck: (deadline: TimeInterval, callbacks: UInt32)?
    }

    private struct Failure {
        let signature: Signature
        var attempts: Int
        /// nil once it has given up.
        var retryAt: TimeInterval?
        let message: String
    }

    private let store: AppPreferenceStore
    private let permissionProvider: any PermissionProviding
    private let scheduler: any Scheduling
    private let makeRoute: RouteFactory

    private var processes: [AudioProcess] = []
    private var devices: [OutputDevice] = []
    private var defaultDeviceUID: String?
    /// The devices connected last time, to notice which ones come and go. nil until the first list.
    private var connectedUIDs: Set<String>?
    /// Devices that have just gone, and until when to wait for them in silence.
    private var holdUntil: [String: TimeInterval] = [:]
    /// Devices that have just come back, and when they can be trusted.
    private var settledAt: [String: TimeInterval] = [:]
    private var routes: [String: ActiveRoute] = [:]
    private var failures: [String: Failure] = [:]
    private var isAsleep = false
    private var isRequestingPermission = false
    private var nextCheck: ScheduledAction?

    init(store: AppPreferenceStore = AppPreferenceStore(),
         permission: any PermissionProviding = SystemAudioCapturePermission(),
         scheduler: any Scheduling = SystemScheduler(),
         makeRoute: @escaping RouteFactory = { try ProcessRouter(process: $0, outputDevice: $1, gain: $2) }) {
        self.store = store
        permissionProvider = permission
        self.scheduler = scheduler
        self.makeRoute = makeRoute
        preferences = store.load()
        fallback = store.loadFallback()
        self.permission = permission.status
    }

    // MARK: Inputs

    func update(processes: [AudioProcess]) {
        self.processes = processes
        reconcile()
    }

    func update(devices: [OutputDevice], defaultDeviceUID: String?) {
        self.devices = devices
        self.defaultDeviceUID = defaultDeviceUID
        // While asleep devices go and come back as they please. What matters is what's there on waking.
        if !isAsleep { noteConnections(grace: Self.reconnectGrace) }
        reconcile()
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

    func systemWillSleep() {
        isAsleep = true
        for active in routes.values { active.route.suspend() }
        // Timers don't advance during sleep. If this one fires, the Mac is awake and the wake
        // notification got lost; without it the routed apps would stay silent.
        nextCheck = scheduler.schedule(after: Self.missedWakeTimeout) { [weak self] in self?.systemDidWake() }
    }

    /// Audio objects can be stale after sleep, so every route is built again.
    func systemDidWake() {
        guard isAsleep else { return }
        isAsleep = false
        for id in Array(routes.keys) { routes[id]?.isStale = true }
        failures = [:]
        noteConnections(grace: Self.wakeGrace)
        reconcile()
    }

    /// Hands every app's audio back to macOS. For quitting.
    func shutDown() {
        nextCheck = nil
        for id in Array(routes.keys) { removeRoute(id) }
    }

    // MARK: User actions

    func preference(for id: String) -> AppPreference { preferences[id] ?? AppPreference() }

    /// nil follows the system's default output. Either way the app keeps its volume.
    func setDevice(_ device: OutputDevice?, for id: String) {
        // A choice made by hand deserves a fresh attempt, right now.
        failures[id] = nil
        if let device { settledAt[device.uid] = nil }
        var preference = preference(for: id)
        preference.deviceUID = device?.uid
        preference.deviceName = device?.name
        setPreference(preference, for: id)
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
        failures[id] = nil
        preferences[id] = nil
        store.save(preferences)
        reconcile()
    }

    /// Tries a route that gave up again.
    func retry(_ id: String) {
        failures[id] = nil
        reconcile()
    }

    func setVolume(_ volume: Float, for id: String) {
        var preference = preference(for: id)
        preference.volume = max(0, volume)
        preference.isMuted = false
        setPreference(preference, for: id)
    }

    func toggleMute(for id: String) {
        var preference = preference(for: id)
        if preference.gain > 0 {
            preference.isMuted = true
        } else {
            preference.isMuted = false
            if preference.volume <= 0 { preference.volume = 1 }
        }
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
        if permission == .notDetermined, preferences.values.contains(where: \.needsRoute) { requestPermission() }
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
    func level(for id: String) -> Float { routes[id]?.route.level ?? 0 }

    // MARK: Reconciling

    private var canCapture: Bool { permission == .authorized || permission == .unavailable }

    func reconcile() {
        guard !isAsleep else { return }
        let status = permissionProvider.status
        if status != permission { permission = status }

        var newStates: [String: RouteState] = [:]
        var wanted: [String: (process: AudioProcess, device: OutputDevice?, gain: Float)] = [:]

        for (id, preference) in preferences {
            let (target, state) = resolve(preference)
            newStates[id] = state
            guard let process = processes.first(where: { $0.id == id }) else { continue }
            switch target {
            case .leave: continue
            case .play(let device, let gain): wanted[id] = (process, device, gain)
            case .silence: wanted[id] = (process, nil, 0)
            }
            if !canCapture {
                wanted[id] = nil
                newStates[id] = .needsPermission
            }
        }
        // An app back at 100% on the default output doesn't need a route, but dropping it in the
        // middle of a sound would be heard, e.g. every time the slider goes past 100%.
        if canCapture {
            for (id, active) in routes where wanted[id] == nil && preferences[id]?.deviceUID == nil {
                guard let device = defaultDevice, active.signature.device == device,
                      let process = processes.first(where: { $0.id == id }), process.isRunningAudio
                else { continue }
                wanted[id] = (process, device, 1)
            }
        }

        for id in Array(routes.keys) where wanted[id] == nil { removeRoute(id) }
        failures = failures.filter { wanted[$0.key] != nil }

        for (id, target) in wanted {
            let signature = Signature(processObjectIDs: target.process.objectIDs, device: target.device)
            if let failure = failures[id], failure.signature != signature { failures[id] = nil }

            do {
                try maintainRoute(id: id, process: target.process, signature: signature, gain: target.gain)
            } catch {
                removeRoute(id)
                recordFailure(id: id, signature: signature, error: error)
            }
            // Once a retry gets a route going, its failure only counts until the device answers.
            let isUnproven = routes[id].map { $0.responseCheck != nil } ?? true
            if let failure = failures[id], isUnproven {
                newStates[id] = .failed(message: failure.message)
            } else if newStates[id] == nil, let device = target.device, preferences[id] != nil {
                newStates[id] = .active(deviceUID: device.uid)
            }
        }

        if newStates != states { states = newStates }
        scheduleNextCheck()
    }

    private var defaultDevice: OutputDevice? { device(defaultDeviceUID) }
    private func device(_ uid: String?) -> OutputDevice? { devices.first { $0.uid == uid } }

    private func resolve(_ preference: AppPreference) -> (target: Target, state: RouteState?) {
        guard let uid = preference.deviceUID else { return (follow(defaultDevice, gain: preference.gain), nil) }

        let now = scheduler.now, name = preference.deviceName
        if let device = device(uid), settledAt[uid].map({ $0 <= now }) ?? true {
            return (.play(device, gain: preference.gain), nil)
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
                return (.play(device, gain: gain), .deviceMissing(name: name, substitute: .device(name: device.name)))
            }
        case .systemDefault: break
        }
        return (follow(defaultDevice, gain: gain), .deviceMissing(name: name, substitute: .systemDefault))
    }

    /// macOS already plays every app on the default output. A route is only needed to change its volume.
    private func follow(_ defaultDevice: OutputDevice?, gain: Float) -> Target {
        guard gain != 1 else { return .leave }
        // For an instant after the default device is unplugged there's no default. Letting go of
        // the app then would play it at full volume on whatever macOS picks next.
        guard let defaultDevice else { return .silence }
        return .play(defaultDevice, gain: gain)
    }

    private func maintainRoute(id: String, process: AudioProcess, signature: Signature, gain: Float) throws {
        let now = scheduler.now
        if routes[id].map({ $0.signature != signature || $0.isStale }) ?? true {
            // The old route keeps the app silenced until the new one takes over, so nothing
            // slips out of the default output in between.
            let old = routes.removeValue(forKey: id)
            defer { old?.route.stop() }
            old?.route.suspend()
            if let failure = failures[id], failure.retryAt.map({ now < $0 }) ?? true { return }
            routes[id] = ActiveRoute(route: try makeRoute(process, signature.device, gain), signature: signature)
        }
        guard var active = routes[id] else { return }
        guard signature.device != nil else { return failures[id] = nil } // Silencing needs nothing else.
        if active.route.gain != gain { active.route.gain = gain }

        if process.isRunningAudio {
            active.quietSince = nil
            if !active.route.isRunning {
                let callbacks = active.route.callbackCount
                try active.route.start()
                active.responseCheck = (now + Self.responseTimeout, callbacks)
            }
        } else if active.route.isRunning {
            let quietSince = active.quietSince ?? now
            active.quietSince = quietSince
            if now - quietSince >= Self.idleGrace {
                active.route.suspend()
                active.quietSince = nil
                active.responseCheck = nil
            }
        }

        if let check = active.responseCheck, now >= check.deadline {
            guard active.route.callbackCount != check.callbacks else { throw CoreAudioError.noResponse }
            active.responseCheck = nil
            failures[id] = nil
        }
        routes[id] = active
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
            message: error.localizedDescription
        )
        let detail = (error as? CoreAudioError)?.logDescription ?? "\(error)"
        routingLog.error("route for \(id, privacy: .public) failed (attempt \(attempts, privacy: .public)): \(detail, privacy: .public)")
    }

    private func scheduleNextCheck() {
        var deadlines: [TimeInterval] = failures.filter { routes[$0.key] == nil }.compactMap(\.value.retryAt)
        for active in routes.values {
            if let quietSince = active.quietSince { deadlines.append(quietSince + Self.idleGrace) }
            if let check = active.responseCheck { deadlines.append(check.deadline) }
        }
        // There's no notification for permission changes, so look while something needs it.
        if states.values.contains(.needsPermission) { deadlines.append(scheduler.now + Self.permissionPollInterval) }

        let chosen = Set(preferences.values.compactMap(\.deviceUID))
        for times in [holdUntil, settledAt] {
            deadlines += times.filter { $0.value > scheduler.now && chosen.contains($0.key) }.values
        }

        guard let next = deadlines.min() else { return nextCheck = nil }
        nextCheck = scheduler.schedule(after: max(0.05, next - scheduler.now)) { [weak self] in self?.reconcile() }
    }
}
