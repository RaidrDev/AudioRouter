import CoreAudio
import Foundation
import OSLog

private let routingLog = Logger(subsystem: "dev.raidr.audiorouter", category: "Routing")

/// What is happening with an app that has a preference.
enum RouteState: Equatable {
    /// Playing through AudioRouter on the chosen device.
    case active(deviceUID: String)
    /// The chosen device isn't connected, so the app plays on the system's default output.
    case deviceMissing(name: String?)
    /// macOS hasn't granted audio recording, so the app is left alone.
    case needsPermission
    case failed(message: String)
}

/// Keeps the audio routes matching what the user chose.
///
/// Everything goes through `reconcile()`: it compares preferences with the apps, devices and
/// permission that exist right now, and creates, rebuilds, pauses or removes routes to match.
/// Any change just triggers it again, so there is no separate path for "app relaunched",
/// "device unplugged" or "Mac woke up" that could be forgotten.
@MainActor
final class RoutingManager: ObservableObject {
    typealias RouteFactory = @MainActor (AudioProcess, OutputDevice, Float) throws -> any AppRoute

    @Published private(set) var preferences: [String: AppPreference]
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

    /// Everything a route is built around. A different value means it has to be rebuilt.
    private struct Signature: Equatable {
        var processObjectIDs: [AudioObjectID]
        var device: OutputDevice
    }

    private struct ActiveRoute {
        let route: any AppRoute
        let signature: Signature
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
        reconcile()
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
        for id in Array(routes.keys) { removeRoute(id) }
        failures = [:]
        reconcile()
    }

    /// Hands every app's audio back to macOS. For quitting.
    func shutDown() {
        nextCheck = nil
        for id in Array(routes.keys) { removeRoute(id) }
    }

    // MARK: User actions

    func preference(for id: String) -> AppPreference { preferences[id] ?? AppPreference() }

    func setDevice(_ device: OutputDevice?, for id: String) {
        failures[id] = nil // A choice made by hand deserves a fresh attempt.
        guard let device else { return setPreference(AppPreference(), for: id) }
        var preference = preference(for: id)
        preference.deviceUID = device.uid
        preference.deviceName = device.name
        setPreference(preference, for: id)
        if permission == .notDetermined { requestPermission() }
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
        preferences[id] = preference.isDefault ? nil : preference
        store.save(preferences)
        reconcile()
    }

    /// Someone with saved routes already decided to use the permission, so ask right away.
    /// Everyone else is asked when they route their first app and can see why.
    func requestPermissionIfRoutesNeedIt() {
        if permission == .notDetermined, !preferences.isEmpty { requestPermission() }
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
        var wanted: [String: (process: AudioProcess, device: OutputDevice, gain: Float)] = [:]

        for (id, preference) in preferences {
            let process = processes.first { $0.id == id }
            let resolved = resolve(preference)
            if let state = resolved.state { newStates[id] = state }
            guard let process else { continue }
            guard let device = resolved.device else { continue }
            guard canCapture else {
                newStates[id] = .needsPermission
                continue
            }
            wanted[id] = (process, device, preference.gain)
        }

        for id in Array(routes.keys) where wanted[id] == nil { removeRoute(id) }
        failures = failures.filter { wanted[$0.key] != nil }

        for (id, target) in wanted {
            let signature = Signature(processObjectIDs: target.process.objectIDs, device: target.device)
            if let current = routes[id], current.signature != signature { removeRoute(id) }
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
            } else if newStates[id] == nil {
                newStates[id] = .active(deviceUID: target.device.uid)
            }
        }

        if newStates != states { states = newStates }
        scheduleNextCheck()
    }

    /// Which device an app should play on through AudioRouter, or nil to leave it alone.
    private func resolve(_ preference: AppPreference) -> (device: OutputDevice?, state: RouteState?) {
        if let device = devices.first(where: { $0.uid == preference.deviceUID }) { return (device, nil) }
        // The device isn't there. Play on the default output, but keep the app's volume:
        // jumping from 20% in headphones to 100% on speakers is the worst way to find out.
        let fallback = preference.gain == 1 ? nil : devices.first { $0.uid == defaultDeviceUID }
        return (fallback, .deviceMissing(name: preference.deviceName))
    }

    private func maintainRoute(id: String, process: AudioProcess, signature: Signature, gain: Float) throws {
        let now = scheduler.now
        if routes[id] == nil {
            if let failure = failures[id], failure.retryAt.map({ now < $0 }) ?? true { return }
            routes[id] = ActiveRoute(route: try makeRoute(process, signature.device, gain), signature: signature)
        }
        guard var active = routes[id] else { return }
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

        guard let next = deadlines.min() else { return nextCheck = nil }
        nextCheck = scheduler.schedule(after: max(0.05, next - scheduler.now)) { [weak self] in self?.reconcile() }
    }
}
