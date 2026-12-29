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

    enum LockState { case off, restoring, locked, disconnected, paused }
    typealias Register = @MainActor (MicrophoneShortcut, @escaping @MainActor () -> Void) -> AnyObject?

    @Published private(set) var preference: Preference
    @Published private(set) var devices: [InputDevice] = []
    @Published private(set) var current: InputDevice?
    @Published private(set) var muted: Bool?
    @Published private(set) var lockState = LockState.off
    @Published private(set) var shortcutUnavailable = false
    @Published private(set) var muteFailed = false

    private let source: any InputDeviceSource
    private let scheduler: any Scheduling
    private let store: AppPreferenceStore
    private let register: Register
    private var hotKey: AnyObject?
    private var deviceListener: AnyObject?
    private var muteListener: AnyObject?
    private var started = false
    private var attempts: [TimeInterval] = []
    private var retry: ScheduledAction?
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
        if let device {
            preference.uid = device.uid
            preference.name = device.name
        }
        preference.enabled = device != nil
        store.saveMicrophone(preference)
        attempts.removeAll()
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

    func refresh() {
        retry = nil
        let list = source.devices()
        if devices != list { devices = list }
        readCurrent()
        guard preference.enabled else { lockState = .off; return }
        guard let target = devices.first(where: { $0.uid == preference.uid }) else {
            lockState = .disconnected
            return
        }
        guard current != target else { lockState = .locked; return }

        // Bound both failed writes and successful writes another app immediately undoes.
        // Neither self-notifications nor a brief disconnect should reset this budget.
        let now = scheduler.now
        attempts.removeAll { now - $0 >= 10 }
        guard attempts.count < 3 else { lockState = .paused; return }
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
            lockState = .locked
        } else {
            scheduleRefresh(after: 1)
        }
    }

    private func scheduleRefresh(after delay: TimeInterval) {
        retry = scheduler.schedule(after: delay) { [weak self] in self?.refresh() }
    }

    private func readCurrent() {
        let id = source.defaultID()
        let device = devices.first { $0.objectID == id }
        if current != device {
            current = device
            muteFailed = false
            muteListener = device.flatMap { device in
                source.observeMute(of: device) { [weak self] in self?.readCurrent() }
            }
        }
        muted = device.flatMap { source.isMuted($0) }
    }

    func toggleMute() {
        // A hotkey can beat the coalesced default-device notification.
        let list = source.devices()
        if devices != list { devices = list }
        readCurrent()
        guard let device = current, let muted else { return }
        do {
            try source.setMuted(!muted, of: device)
            muteFailed = false
        } catch {
            muteFailed = true
            microphoneLog.error("Could not change input mute: \(error, privacy: .public)")
        }
        readCurrent()
    }
}
