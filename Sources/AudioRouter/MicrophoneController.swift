import CoreAudio
import Foundation
import OSLog

private let microphoneLog = Logger(subsystem: "dev.raidr.audiorouter", category: "Microphone")

@MainActor
final class MicrophoneController: ObservableObject {
    struct Preference: Codable, Equatable {
        var enabled = false
        var uid: String?
        var name: String?
        var shortcut: MicrophoneShortcut = .off
    }

    enum LockState { case off, restoring, locked, disconnected, paused, stopped }
    typealias Register = @MainActor (MicrophoneShortcut, @escaping @MainActor () -> Void) -> AnyObject?

    @Published private(set) var preference: Preference
    @Published private(set) var devices: [InputDevice] = []
    @Published private(set) var current: InputDevice?
    @Published private(set) var muted: Bool?
    @Published private(set) var lockState = LockState.off
    @Published private(set) var shortcutUnavailable = false
    @Published private(set) var muteWarning: String?
    var muteFailed: Bool { muteWarning != nil }
    var announceWarning: (String) -> Void = { _ in }

    private let source: any InputDeviceSource
    private let scheduler: any Scheduling
    private let store: AppPreferenceStore
    private let register: Register
    private var hotKey: AnyObject?
    private var deviceListener: AnyObject?
    private var muteListeners: [AudioObjectID: AnyObject] = [:]
    private var mutedHere = Set<String>()
    private var verifications: [String: (muted: Bool, check: ScheduledAction)] = [:]
    private var dismissWarning: ScheduledAction?
    private var muteDuringRestore = false
    private var onSettled: (() -> Void)?
    private var started = false
    private var attempts: [TimeInterval] = []
    private var retry: ScheduledAction?
    private var backoff = 0
    private var stoppedInputs: Set<AudioObjectID>?
    private var lockedSince: TimeInterval?
    private lazy var refreshSoon = Coalescer(scheduler: scheduler, delay: 0.1) { [weak self] in self?.refresh() }

    init(source: any InputDeviceSource = CoreAudioInputSource(),
         scheduler: any Scheduling = SystemScheduler(),
         store: AppPreferenceStore = AppPreferenceStore(),
         register: @escaping Register = { MicrophoneHotKey($0, action: $1) }) {
        self.source = source
        self.scheduler = scheduler
        self.store = store
        self.register = register
        preference = store.loadMicrophone()
    }

    func start() {
        guard !started else { return }
        started = true
        deviceListener = source.observeDevices { [weak self] in self?.refreshSoon.trigger() }
        refresh()
        updateShortcut()
    }

    /// Unlocking leaves the default alone and remembers the last choice.
    func lock(to device: InputDevice?) {
        if let device { return lock(uid: device.uid, name: device.name) }
        preference.enabled = false
        savePreferenceAndRefresh()
    }

    /// The microphone doesn't have to be connected: the lock waits for it.
    func lock(uid: String, name: String) {
        preference.uid = uid
        preference.name = name
        preference.enabled = true
        savePreferenceAndRefresh()
    }

    private func savePreferenceAndRefresh() {
        store.saveMicrophone(preference)
        muteDuringRestore = false
        resetAttempts()
        refresh()
    }

    func setShortcut(_ shortcut: MicrophoneShortcut) {
        preference.shortcut = shortcut
        store.saveMicrophone(preference)
        updateShortcut()
    }

    private func updateShortcut() {
        hotKey = nil
        let shortcut = preference.shortcut
        if shortcut != .off {
            hotKey = register(shortcut) { [weak self] in self?.toggleMute() }
        }
        shortcutUnavailable = shortcut != .off && hotKey == nil
    }

    /// Opening the panel must never resume or reschedule a paused lock.
    func readInputs() {
        let list = source.devices()
        if devices != list { devices = list }
        readCurrent()
    }

    private var preferred: InputDevice? {
        guard preference.enabled else { return nil }
        return devices.first { $0.uid == preference.uid }
    }

    private func resetAttempts() {
        retry = nil
        attempts.removeAll()
        backoff = 0
        stoppedInputs = nil
        lockedSince = nil
    }

    func systemDidWake() {
        resetAttempts()
        refresh()
    }

    func refresh() {
        readInputs()
        guard preference.enabled else { lockState = .off; return }
        if let stoppedInputs, stoppedInputs != Set(devices.map(\.objectID)) {
            resetAttempts()
        }
        guard let target = preferred else {
            retry = nil
            muteDuringRestore = false
            lockState = .disconnected
            return
        }
        let now = scheduler.now
        guard current != target else {
            retry = nil
            muteDuringRestore = false
            stoppedInputs = nil
            if lockState != .locked { lockedSince = now }
            lockState = .locked
            return
        }

        // A notification (including our own) can't shorten a pause. A stable
        // lock earns a fresh budget, an immediately overridden write doesn't.
        if stoppedInputs != nil || (lockState == .paused && retry != nil) { return }
        if let lockedSince, now - lockedSince >= 10 { resetAttempts() }
        lockedSince = nil
        attempts.removeAll { now - $0 >= 10 }
        if attempts.count >= 3 || (backoff > 0 && !attempts.isEmpty) {
            let delays: [TimeInterval] = [30, 60, 300, 300, 300]
            if backoff < delays.count {
                lockState = .paused
                scheduleRefresh(after: delays[backoff])
                backoff += 1
            } else {
                retry = nil
                stoppedInputs = Set(devices.map(\.objectID))
                lockState = .stopped
            }
            if muteDuringRestore { muteFallback() }
            return
        }
        lockState = .restoring
        if let last = attempts.last, now - last < 1 {
            scheduleRefresh(after: 1 - (now - last))
            return
        }
        attempts.append(now)
        do {
            try source.setDefault(target)
        } catch {
            microphoneLog.error("Could not restore the default input: \(error, privacy: .public)")
        }
        // Core Audio can acknowledge a write before the new default becomes visible.
        readCurrent()
        if current == target {
            retry = nil
            muteDuringRestore = false
            lockedSince = now
            lockState = .locked
        } else {
            scheduleRefresh(after: 1)
        }
    }

    private func scheduleRefresh(after delay: TimeInterval) {
        retry = scheduler.schedule(after: delay) { [weak self] in
            self?.retry = nil
            self?.refresh()
        }
    }

    private func readCurrent() {
        let id = source.defaultID()
        let device = devices.first { $0.objectID == id }
        if current != device { current = device }
        muted = device.flatMap { source.isMuted($0) }

        // Keep listening to inputs we muted even after a default change. Once
        // unmuted externally, a later external mute is no longer ours to undo.
        var listeners: [AudioObjectID: AnyObject] = [:]
        for input in devices where input == current || mutedHere.contains(input.uid) {
            let value = input == current ? muted : source.isMuted(input)
            if value == false {
                let wasOurs = mutedHere.remove(input.uid) != nil
                if wasOurs && input == preferred { muteDuringRestore = false }
            }
            guard input == current || mutedHere.contains(input.uid) else { continue }
            let id = input.objectID
            listeners[id] = muteListeners[id] ?? source.observeMute(of: input) { [weak self] in
                self?.readCurrent()
            }
        }
        muteListeners = listeners
    }

    func toggleMute() {
        // A hotkey can beat the coalesced default-device notification, or
        // arrive during the cooldown before we switch back to the pinned mic.
        readInputs()
        let paused = lockState == .paused || lockState == .stopped
        let target = paused ? current : preferred ?? current
        guard let target, let value = source.isMuted(target) else {
            warnAboutMute()
            return
        }
        muteWarning = nil
        muteDuringRestore = !value && target != current
        writeMute(!value, to: target)
    }

    /// The shortcut targeted the preferred mic but the switch failed. Never
    /// toggle an already-muted fallback or unmute the preferred mic implicitly.
    private func muteFallback() {
        muteDuringRestore = false
        guard let current, let muted else {
            warnAboutMute()
            return
        }
        if !muted { writeMute(true, to: current) }
        if muteWarning == nil {
            warnAboutMute(String(localized: "Couldn't switch microphones. Check mute on \(current.name)."))
        }
    }

    private func warnAboutMute(_ message: String = String(localized: "Couldn't change microphone mute.")) {
        muteWarning = message
        announceWarning(message)
        dismissWarning = scheduler.schedule(after: 5) { [weak self] in self?.muteWarning = nil }
    }

    private func writeMute(_ value: Bool, to device: InputDevice) {
        do {
            try source.setMuted(value, of: device)
        } catch {
            warnAboutMute()
            microphoneLog.error("Could not change input mute: \(error, privacy: .public)")
            return
        }
        let uid = device.uid
        let appliedImmediately = source.isMuted(device) == value
        if value, appliedImmediately { mutedHere.insert(uid) }
        readCurrent()
        // Check the device we wrote to, even if the default has changed.
        // A newer toggle on the same input supersedes this check.
        let check = scheduler.schedule(after: 0.3) { [weak self] in
            guard let self else { return }
            verifications[uid] = nil
            readInputs()
            if devices.contains(device), source.isMuted(device) == value {
                // Don't reclaim a mute that another app cleared and set again.
                if value, !appliedImmediately {
                    mutedHere.insert(uid)
                    readCurrent()
                }
            } else if !appliedImmediately {
                warnAboutMute()
            }
            if verifications.isEmpty {
                let completion = onSettled
                onSettled = nil
                completion?()
            }
        }
        verifications[uid] = (value, check)
    }

    /// Whether someone who is muted now could be heard after changing the lock without asking.
    /// Not every microphone can be muted, so the only sure way is not to change it. nil unlocks,
    /// which leaves macOS free to choose any.
    func couldUnmute(byLockingTo uid: String?) -> Bool {
        readInputs()
        if let target = devices.first(where: { $0.uid == uid }), source.isMuted(target) == true { return false }
        // Connecting a headset can already have moved the input away from the muted one.
        return muted == true || preferred.flatMap { source.isMuted($0) } == true
            || verifications.values.contains(where: \.muted) || !mutedByAudioRouter().isEmpty
    }

    var hasMuteChanges: Bool { !mutedHere.isEmpty || !verifications.isEmpty }

    func whenMuteSettles(_ completion: @escaping () -> Void) {
        if verifications.isEmpty { completion() } else { onSettled = completion }
    }

    func mutedByAudioRouter() -> [InputDevice] {
        readInputs()
        return devices.filter { mutedHere.contains($0.uid) && source.isMuted($0) == true }
    }

    func unmuteForQuit(_ confirmed: [InputDevice], completion: @escaping (Bool) -> Void) {
        for device in mutedByAudioRouter() where confirmed.contains(device) {
            writeMute(false, to: device)
        }
        whenMuteSettles { [weak self] in
            guard let self else { return }
            completion(confirmed.allSatisfy { source.isMuted($0) == false })
        }
    }
}
