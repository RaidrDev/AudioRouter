import Foundation

/// Saves the current setup as profiles and brings them back, by hand or when a device connects.
///
/// It only changes what the user could change in the panel. Missing devices, retries and
/// permission stay with `RoutingManager` and `MicrophoneController`.
@MainActor
final class ProfileController: ObservableObject {
    @Published private(set) var profiles: [AudioProfile]
    @Published private var lastAppliedID: UUID?
    /// The profile applied by itself without its microphone, because the user was muted.
    @Published private var keptMutedID: UUID?

    /// How long a device has to stay connected before its profile is applied.
    static let settleTime: TimeInterval = 1.5
    /// A device back sooner than this never really left. Bluetooth headsets drop out when they
    /// change mode, and that must not undo what the user changed since the profile was applied.
    static let rearmTime: TimeInterval = 10
    /// Bluetooth, docks and monitors take a while to come back after sleep.
    static let wakeGrace: TimeInterval = 8
    static let missedWakeTimeout: TimeInterval = 10

    /// Everything a profile can change, to notice when the user does it first.
    private struct Setup: Equatable {
        let apps: [String: AppPreference]
        let lockedMicrophone: String?
    }

    private let store: AppPreferenceStore
    private let scheduler: any Scheduling
    private let routing: RoutingManager
    private let microphone: MicrophoneController

    private var devices: [OutputDevice] = []
    /// The devices connected last time. nil until the first list: being there at launch isn't connecting.
    private var connectedUIDs: Set<String>?
    /// The ones there were when the Mac went to sleep, until it really wakes up.
    private var connectedBeforeSleep: Set<String>?
    /// When each device that was connected before went away, counting the time asleep: one that
    /// left last night has been gone for hours.
    private var goneSince: [String: TimeInterval] = [:]
    /// Devices that have just connected, whose profile is about to be applied.
    private var arrivals: Set<String> = []
    private var setupOnArrival: Setup?
    private var arrivalCheck: ScheduledAction?
    private var isAsleep = false
    private var missedWakeCheck: ScheduledAction?

    init(store: AppPreferenceStore, scheduler: any Scheduling,
         routing: RoutingManager, microphone: MicrophoneController) {
        self.store = store
        self.scheduler = scheduler
        self.routing = routing
        self.microphone = microphone
        let library = store.loadProfiles()
        profiles = library.profiles
        lastAppliedID = library.lastAppliedID
    }

    // MARK: State for the panel

    /// The profile in use, until something it set is changed.
    var active: AudioProfile? {
        profiles.first { $0.id == lastAppliedID && matchesCurrentSetup($0) }
    }

    /// The profile whose microphone was left out, to say so.
    var keptMuted: AudioProfile? {
        profiles.first { $0.id == keptMutedID && $0.id == lastAppliedID && !matchesMicrophone($0) }
    }

    /// A notice can arrive while the panel is closing. Only clear the one it displayed.
    func dismissNotice(shownFor id: UUID?) {
        guard let id, id == keptMutedID else { return }
        keptMutedID = nil
    }

    /// Whether there's anything to put in a new profile. Like when saving, `apps` is the panel's list.
    func canSave(_ apps: [AppEntry]) -> Bool { !choices(for: apps).isEmpty || lockedMicrophone != nil }

    /// The devices a profile asks for that aren't connected now.
    func missingDevices(in profile: AudioProfile) -> [String] {
        let outputs = Set(devices.map(\.uid))
        var names = Set(profile.apps.values.compactMap { app in
            app.deviceUID.flatMap { outputs.contains($0) ? nil : app.deviceName ?? String(localized: "Unknown device") }
        })
        if case .locked(let device) = profile.microphone, !microphone.devices.contains(where: { $0.uid == device.uid }) {
            names.insert(device.name)
        }
        return names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private func matchesMicrophone(_ profile: AudioProfile) -> Bool {
        switch profile.microphone {
        case nil: true
        case .followSystem: !microphone.preference.enabled
        case .locked(let device): microphone.preference.enabled && microphone.preference.uid == device.uid
        }
    }

    private func matchesCurrentSetup(_ profile: AudioProfile) -> Bool {
        matchesMicrophone(profile) && profile.apps.allSatisfy { id, saved in
            let current = routing.preference(for: id)
            return current.deviceUID == saved.deviceUID && current.volume == saved.volume && current.isMuted == saved.isMuted
                && (profile.includesEqualizer != true || current.equalizer.matches(saved.equalizer))
        }
    }

    // MARK: User actions

    func saveCurrent(as name: String, apps: [AppEntry]) {
        guard let name = availableName(name) else { return }
        let profile = AudioProfile(name: name, apps: choices(for: apps), includesEqualizer: true, microphone: lockedMicrophone)
        profiles.append(profile)
        lastAppliedID = profile.id
        save()
    }

    /// Replaces what the profile holds. Its name and its device stay, and so does what it does with
    /// the microphone unless there's one locked now.
    func update(_ id: UUID, apps: [AppEntry]) {
        change(id) {
            $0.apps = choices(for: apps)
            $0.includesEqualizer = true
            $0.microphone = lockedMicrophone ?? $0.microphone
        }
        lastAppliedID = id
        save()
    }

    func rename(_ id: UUID, to name: String) {
        guard let name = availableName(name, for: id) else { return }
        change(id) { $0.name = name }
    }

    func setMicrophone(_ choice: AudioProfile.Microphone?, for id: UUID) {
        change(id) { $0.microphone = choice }
    }

    /// A device applies one profile at most, so it leaves the one it had.
    func setTrigger(_ device: AudioProfile.Device?, for id: UUID) {
        if let device {
            for other in profiles where other.trigger?.uid == device.uid { change(other.id) { $0.trigger = nil } }
        }
        change(id) { $0.trigger = device }
    }

    func delete(_ id: UUID) {
        profiles.removeAll { $0.id == id }
        save()
    }

    func apply(_ id: UUID) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        apply(profile, byHand: true)
    }

    private func apply(_ profile: AudioProfile, byHand: Bool) {
        forgetArrivals()
        keptMutedID = nil
        var apps = profile.apps
        if profile.includesEqualizer != true {
            for id in apps.keys { apps[id]?.equalizer = routing.preference(for: id).equalizer }
        }
        routing.apply(apps, byHand: byHand)
        applyMicrophone(of: profile, byHand: byHand)
        lastAppliedID = profile.id
        save()
    }

    private func applyMicrophone(of profile: AudioProfile, byHand: Bool) {
        guard let choice = profile.microphone else { return }
        var device: AudioProfile.Device?
        if case .locked(let locked) = choice { device = locked }
        // Someone muted in a call must not be heard just because they plugged something in.
        if !byHand, microphone.couldUnmute(byLockingTo: device?.uid) {
            keptMutedID = profile.id
        } else if let device {
            microphone.lock(uid: device.uid, name: device.name)
        } else {
            microphone.lock(to: nil)
        }
    }

    private func change(_ id: UUID, _ edit: (inout AudioProfile) -> Void) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        edit(&profiles[index])
        save()
    }

    private func save() { store.saveProfiles(ProfileLibrary(profiles: profiles, lastAppliedID: lastAppliedID)) }

    /// nil if it's blank. Two profiles with the same name couldn't be told apart.
    private func availableName(_ name: String, for id: UUID? = nil) -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let taken = Set(profiles.filter { $0.id != id }.map { $0.name.lowercased() })
        var candidate = name, number = 2
        while taken.contains(candidate.lowercased()) {
            candidate = "\(name) \(number)"
            number += 1
        }
        return candidate
    }

    /// What the panel shows for each app, changed or not.
    private func choices(for apps: [AppEntry]) -> [String: AppPreference] {
        var choices: [String: AppPreference] = [:]
        // A process number means nothing next time.
        for app in apps where !app.id.hasPrefix("pid:") {
            var preference = routing.preference(for: app.id)
            preference.appName = preference.appName ?? app.name
            choices[app.id] = preference
        }
        return choices
    }

    /// Without a lock there's nothing to bring back, so the profile won't undo one either. That can
    /// be asked for afterwards.
    private var lockedMicrophone: AudioProfile.Microphone? {
        let preference = microphone.preference
        guard preference.enabled, let uid = preference.uid else { return nil }
        return .locked(.init(uid: uid, name: preference.name ?? uid))
    }

    // MARK: Devices that connect

    func update(devices: [OutputDevice]) {
        self.devices = devices
        // While asleep devices go and come back as they please. What matters is what's there on waking.
        if !isAsleep { noteConnections(goneAt: scheduler.nowIncludingSleep) }
    }

    func systemWillSleep() {
        isAsleep = true
        arrivalCheck = nil
        // Kept if there's one: a wake in the background can be followed by more sleep. A device
        // that was still arriving hasn't had its profile applied, so it isn't one of them.
        connectedBeforeSleep = connectedBeforeSleep ?? connectedUIDs?.subtracting(arrivals)
        // Timers don't advance during sleep. If this one fires, either the wake notification got
        // lost, or the Mac is awake in the background and the real one is still to come.
        missedWakeCheck = scheduler.schedule(after: Self.missedWakeTimeout) { [weak self] in self?.resume() }
    }

    func systemDidWake() {
        guard isAsleep || connectedBeforeSleep != nil else { return }
        let before = connectedBeforeSleep ?? []
        connectedBeforeSleep = nil
        // The ones that went during sleep and are already back never really left.
        for uid in arrivals.intersection(before) {
            arrivals.remove(uid)
            goneSince[uid] = nil
        }
        if arrivals.isEmpty { forgetArrivals() }
        resume()
        // Those still missing get their time from now, even if a wake in the background noticed.
        for uid in before.subtracting(devices.map(\.uid)) { goneSince[uid] = scheduler.nowIncludingSleep + Self.wakeGrace }
    }

    private func resume() {
        isAsleep = false
        missedWakeCheck = nil
        noteConnections(goneAt: scheduler.nowIncludingSleep + Self.wakeGrace)
        if !arrivals.isEmpty { scheduleArrivalCheck() }
    }

    private func noteConnections(goneAt: TimeInterval) {
        let current = Set(devices.map(\.uid))
        guard let previous = connectedUIDs else {
            // There's always some output, so an empty list is Core Audio still starting.
            if !current.isEmpty { connectedUIDs = current }
            return
        }
        connectedUIDs = current
        for uid in previous.subtracting(current) where arrivals.remove(uid) == nil { goneSince[uid] = goneAt }

        var hasArrivals = false
        for uid in current.subtracting(previous) {
            let isBack = goneSince[uid].map { scheduler.nowIncludingSleep - $0 < Self.rearmTime } ?? false
            guard !isBack, profiles.contains(where: { $0.trigger?.uid == uid }) else {
                goneSince[uid] = nil
                continue
            }
            // It keeps its `goneSince` until its profile is applied: if it drops out before that,
            // coming back still counts as connecting.
            arrivals.insert(uid)
            hasArrivals = true
        }
        if arrivals.isEmpty {
            forgetArrivals()
        } else if hasArrivals {
            if setupOnArrival == nil { setupOnArrival = setup }
            scheduleArrivalCheck()
        }
    }

    private func scheduleArrivalCheck() {
        arrivalCheck = scheduler.schedule(after: Self.settleTime) { [weak self] in self?.applyArrival() }
    }

    private func applyArrival() {
        // A dock can bring several devices at once. One profile is enough: the first in the list.
        let profile = profiles.first { $0.trigger.map { arrivals.contains($0.uid) } ?? false }
        // Someone is already choosing by hand, and that wins.
        let isUntouched = setup == setupOnArrival
        forgetArrivals()
        if let profile, isUntouched { apply(profile, byHand: false) }
    }

    private func forgetArrivals() {
        for uid in arrivals { goneSince[uid] = nil }
        arrivals = []
        setupOnArrival = nil
        arrivalCheck = nil
    }

    private var setup: Setup { Setup(apps: routing.preferences, lockedMicrophone: lockedUID) }
    private var lockedUID: String? { microphone.preference.enabled ? microphone.preference.uid : nil }
}
