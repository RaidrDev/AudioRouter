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
    /// The app, the device it should play on, the device it plays on by itself if that one has
    /// more than two channels, and the volume. Without a device, the route only silences the app.
    typealias RouteFactory = @MainActor (AudioProcess, OutputDevice?, OutputDevice?, Float) throws -> any AppRoute

    @Published private(set) var preferences: [String: AppPreference]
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
    static let permissionPollInterval: TimeInterval = 2
    static let missedWakeTimeout: TimeInterval = 10
    /// Changes closer together than this are one drag of the slider.
    static let dragPause: TimeInterval = 1

    /// Everything a route is built around. A different value means it has to be rebuilt.
    private struct Signature: Equatable {
        var processObjectIDs: [AudioObjectID]
        var device: OutputDevice?
        var source: OutputDevice?
    }

    private struct Target {
        let process: AudioProcess
        let signature: Signature
        let gain: Float
    }

    private struct ActiveRoute {
        let route: any AppRoute
        let signature: Signature
        /// Built before the Mac slept, so its audio objects can't be trusted.
        var isStale = false
        var quietSince: TimeInterval?
        /// By when the device has to have asked for more audio. Only while the app plays: the
        /// device doesn't start until the tap gets a sound, and a short one can end before that.
        var responseCheck: (deadline: TimeInterval, callbacks: UInt32)?
        var hasResponded = false

        var isWaitingForDevice: Bool { responseCheck != nil && !hasResponded }
    }

    private struct Failure {
        let signature: Signature
        var attempts: Int
        /// nil once it has given up.
        var retryAt: TimeInterval?
        let message: String
        /// What was tried in its place and didn't work either.
        var uselessSubstitutes: [Signature] = []
    }

    private let store: AppPreferenceStore
    private let permissionProvider: any PermissionProviding
    private let scheduler: any Scheduling
    private let makeRoute: RouteFactory

    private var processes: [AudioProcess] = []
    private var devices: [OutputDevice] = []
    private var defaultDeviceUID: String?
    /// The device each app plays on by itself, if last seen on one other than the default.
    private var ownOutputs: [String: AudioObjectID] = [:]
    /// The volume each app had before the current drag of its slider.
    private var volumesBeforeDrag: [String: (volume: Float, lastChange: TimeInterval)] = [:]
    private var routes: [String: ActiveRoute] = [:]
    private var failures: [String: Failure] = [:]
    private var isAsleep = false
    private var isRequestingPermission = false
    private var nextCheck: ScheduledAction?

    init(store: AppPreferenceStore = AppPreferenceStore(),
         permission: any PermissionProviding = SystemAudioCapturePermission(),
         scheduler: any Scheduling = SystemScheduler(),
         makeRoute: @escaping RouteFactory = { try ProcessRouter(process: $0, outputDevice: $1, source: $2, gain: $3) }) {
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
        noteOwnOutputs()
        reconcile()
    }

    func update(devices: [OutputDevice], defaultDeviceUID: String?) {
        self.devices = devices
        self.defaultDeviceUID = defaultDeviceUID
        noteOwnOutputs()
        reconcile()
    }

    /// A paused app isn't on any device, so remember. Rebuilding its route when it pauses, and
    /// again when it resumes, would cut the start of the sound.
    private func noteOwnOutputs() {
        let known = Set(processes.map(\.id))
        ownOutputs = ownOutputs.filter { known.contains($0.key) }
        for process in processes where !process.outputDeviceIDs.isEmpty {
            let isOnDefault = process.outputDeviceIDs == [defaultDevice?.objectID]
            // With several at once there's no single one to listen to.
            ownOutputs[process.id] = isOnDefault ? nil : process.outputDeviceIDs.count == 1 ? process.outputDeviceIDs[0] : .unknown
        }
    }

    private func source(of process: AudioProcess) -> OutputDevice? {
        let device = if let own = ownOutputs[process.id] { devices.first { $0.objectID == own } } else { defaultDevice }
        guard let device, device.format.channelCount > 2 else { return nil }
        return device
    }

    private var defaultDevice: OutputDevice? { devices.first { $0.uid == defaultDeviceUID } }

    func systemWillSleep() {
        isAsleep = true
        for active in routes.values { active.route.suspend() }
        // Timers don't advance during sleep. If this one fires, either the wake notification got
        // lost, and without this the routed apps would stay silent, or the Mac is awake in the
        // background with its lid closed, and the real notification is still to come.
        nextCheck = scheduler.schedule(after: Self.missedWakeTimeout) { [weak self] in self?.resume() }
    }

    func systemDidWake() { resume() }

    /// Audio objects can be stale after sleep, so every route is built again.
    private func resume() {
        isAsleep = false
        for id in Array(routes.keys) { routes[id]?.isStale = true }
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
        var wanted: [String: Target] = [:]

        for (id, preference) in preferences {
            let resolved = resolve(preference)
            if let state = resolved.state { newStates[id] = state }
            guard let process = processes.first(where: { $0.id == id }), let device = resolved.device else { continue }
            guard canCapture else {
                newStates[id] = .needsPermission
                continue
            }
            wanted[id] = target(process, device, gain: preference.gain)
        }

        for id in Array(routes.keys) where wanted[id] == nil { removeRoute(id) }
        failures = failures.filter { wanted[$0.key] != nil }

        for (id, target) in wanted {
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
            let isWorking = routes[id].map { $0.signature == target.signature && !$0.isWaitingForDevice } ?? false
            if let failure = failures[id], !isWorking {
                newStates[id] = .failed(message: failure.message)
            } else if newStates[id] == nil, let device = target.signature.device {
                newStates[id] = .active(deviceUID: device.uid)
            }
        }

        if newStates != states { states = newStates }
        scheduleNextCheck()
    }

    private func target(_ process: AudioProcess, _ device: OutputDevice?, gain: Float) -> Target {
        let signature = Signature(processObjectIDs: process.objectIDs, device: device, source: device == nil ? nil : source(of: process))
        return Target(process: process, signature: signature, gain: gain)
    }

    /// Which device an app should play on through AudioRouter, or nil to leave it alone.
    private func resolve(_ preference: AppPreference) -> (device: OutputDevice?, state: RouteState?) {
        if let device = devices.first(where: { $0.uid == preference.deviceUID }) { return (device, nil) }
        // The device isn't there. Play on the default output, but keep the app's volume:
        // jumping from 20% in headphones to 100% on speakers is the worst way to find out.
        let fallback = preference.gain == 1 ? nil : defaultDevice
        return (fallback, .deviceMissing(name: preference.deviceName))
    }

    /// Where an app plays while its device doesn't work. An app that was turned down or muted must
    /// not end up at full volume, so letting go of it is only an option at 100%.
    private func substitutes(for target: Target) -> [Target] {
        guard target.gain < 1 else { return [] }
        let silence = self.target(target.process, nil, gain: 0)
        guard target.gain > 0, let defaultDevice, defaultDevice != target.signature.device else { return [silence] }
        return [self.target(target.process, defaultDevice, gain: target.gain), silence]
    }

    private func substituteRoute(id: String, for target: Target) {
        for substitute in substitutes(for: target) where failures[id]?.uselessSubstitutes.contains(substitute.signature) != true {
            do { return try maintainRoute(id: id, substitute) } catch {
                failures[id]?.uselessSubstitutes.append(substitute.signature)
                routingLog.error("substitute for \(id, privacy: .private) failed: \(error, privacy: .public)")
            }
        }
        removeRoute(id)
    }

    private func maintainRoute(id: String, _ target: Target) throws {
        let now = scheduler.now
        if routes[id].map({ $0.signature != target.signature || $0.isStale }) ?? true {
            // The old route keeps the app silenced until the new one takes over, so nothing
            // slips out of the default output in between.
            let old = routes[id]?.route
            old?.suspend()
            let new = try makeRoute(target.process, target.signature.device, target.signature.source, target.gain)
            routes[id] = ActiveRoute(route: new, signature: target.signature)
            old?.stop()
        }
        guard var active = routes[id] else { return }
        defer { routes[id] = active }
        guard target.signature.device != nil else { return deviceResponded(id, &active) } // Silencing needs nothing else.
        if active.route.gain != target.gain { active.route.gain = target.gain }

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
            let quietSince = active.quietSince ?? now
            active.quietSince = quietSince
            if now - quietSince >= Self.idleGrace {
                active.route.suspend()
                active.quietSince = nil
            }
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

    private func scheduleNextCheck() {
        var deadlines: [TimeInterval] = failures.values.compactMap(\.retryAt).filter { $0 > scheduler.now }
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
