import AppKit
import ApplicationServices

/// A volume key going down or up.
struct VolumeKeyPress: Equatable {
    enum Key { case up, down, mute }

    let key: Key
    let isDown: Bool
    let isRepeat: Bool
    /// With Option and Shift, macOS moves the volume in quarters of a step.
    let isFine: Bool

    /// Event type and subtype of the media keys, from IOKit's `IOLLEvent.h` and `ev_keymap.h`.
    static let systemDefined: UInt32 = 14
    private static let auxiliaryKeys: Int16 = 8

    init(key: Key, isDown: Bool = true, isRepeat: Bool = false, isFine: Bool = false) {
        self.key = key
        self.isDown = isDown
        self.isRepeat = isRepeat
        self.isFine = isFine
    }

    /// nil for any other key. The key's code is in the top half of `data`, its state in the next
    /// byte and whether it's repeating in the last bit.
    init?(subtype: Int16, data: Int, modifiers: NSEvent.ModifierFlags) {
        guard subtype == Self.auxiliaryKeys else { return nil }
        switch Int32((data >> 16) & 0xFFFF) {
        case NX_KEYTYPE_SOUND_UP: key = .up
        case NX_KEYTYPE_SOUND_DOWN: key = .down
        case NX_KEYTYPE_MUTE: key = .mute
        default: return nil
        }
        switch (data >> 8) & 0xFF {
        case Int(NX_KEYDOWN): isDown = true
        case Int(NX_KEYUP): isDown = false
        default: return nil
        }
        isRepeat = data & 1 == 1
        isFine = modifiers.isSuperset(of: [.option, .shift])
        // Option alone opens the Sound settings. That's still for macOS.
        if modifiers.contains(.option), !isFine { return nil }
    }
}

/// Lets only the volume keys through to AudioRouter, for as long as it's alive. macOS gives it
/// media keys and nothing that is typed.
final class VolumeKeyTap {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private let handler: @MainActor (VolumeKeyPress) -> Bool
    private let onDisabled: @MainActor () -> Void

    /// The handler says whether the press was for AudioRouter. If it wasn't, macOS gets it. Every key
    /// waits for its answer, and macOS switches off a tap that is slow, so it only has to decide. It
    /// must not release the tap either. Without the Accessibility permission this returns nil, and
    /// never asks for it.
    @MainActor
    init?(handler: @escaping @MainActor (VolumeKeyPress) -> Bool, onDisabled: @escaping @MainActor () -> Void) {
        self.handler = handler
        self.onDisabled = onDisabled
        let callback: CGEventTapCallBack = { _, type, event, context in
            let pass = Unmanaged.passUnretained(event)
            guard let context else { return pass }
            let tap = Unmanaged<VolumeKeyTap>.fromOpaque(context).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                MainActor.assumeIsolated { tap.onDisabled() }
                return pass
            }
            guard type.rawValue == VolumeKeyPress.systemDefined, let key = NSEvent(cgEvent: event),
                  let press = VolumeKeyPress(subtype: key.subtype.rawValue, data: key.data1, modifiers: key.modifierFlags)
            else { return pass }
            return MainActor.assumeIsolated { tap.handler(press) } ? nil : pass
        }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1) << VolumeKeyPress.systemDefined, callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else { return nil }
        self.port = port
        // The main run loop, so the callback is on the main thread and can't outlive `self`.
        source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    deinit {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
    }
}

@MainActor
protocol AccessibilityChecking: AnyObject {
    /// Never shows anything.
    var isTrusted: Bool { get }
    /// Shows macOS's own dialog.
    func request()
}

@MainActor
final class SystemAccessibility: AccessibilityChecking {
    var isTrusted: Bool { AXIsProcessTrusted() }
    func request() {
        // The name of `kAXTrustedCheckOptionPrompt`, a global variable that Swift 6 won't let us read.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }
}

/// Makes the volume keys work for a default output without a volume of its own, where macOS only
/// shows a crossed-out icon. Off until someone turns it on, because it takes the Accessibility
/// permission. Nothing else depends on it.
@MainActor
final class VolumeKeyController: ObservableObject {
    typealias TapFactory = @MainActor (_ handler: @escaping @MainActor (VolumeKeyPress) -> Bool, _ onDisabled: @escaping @MainActor () -> Void) -> AnyObject?

    @Published private(set) var isEnabled: Bool
    /// It's on, but macOS hasn't granted the permission.
    @Published private(set) var needsPermission = false

    /// macOS doesn't say when the permission is granted. Someone who has just been asked is probably
    /// on their way to do it, so look for a minute. After that, only when the panel opens.
    static let permissionPollInterval: TimeInterval = 2
    static let permissionPolls = 30
    /// macOS switches off a tap that takes too long. Trying again right away could go on forever.
    static let restartDelay: TimeInterval = 1

    /// Called after each press that did something, with the device, its volume and whether it's muted.
    var showFeedback: (OutputDevice, Float, Bool) -> Void = { _, _, _ in }

    /// Without the permission to capture audio, no volume set here reaches the sound.
    var canChangeSound: () -> Bool = { true }
    /// Called after a press that was left to macOS because of that.
    var askToChangeSound: () -> Void = {}

    private let systemAudio: SystemAudioController
    private let store: AppPreferenceStore
    private let scheduler: any Scheduling
    private let permission: any AccessibilityChecking
    private let makeTap: TapFactory
    private var hasSoftwareDefault = false
    private var tap: AnyObject?
    private var poll: ScheduledAction?
    private var restart: ScheduledAction?
    /// The keys being held down that macOS didn't get.
    private var taken: Set<VolumeKeyPress.Key> = []
    /// What to do as soon as the tap has answered, in order.
    private var pending: [@MainActor () -> Void] = []
    private var nextTurn: ScheduledAction?

    init(systemAudio: SystemAudioController, store: AppPreferenceStore, scheduler: any Scheduling,
         permission: any AccessibilityChecking = SystemAccessibility(),
         makeTap: @escaping TapFactory = { VolumeKeyTap(handler: $0, onDisabled: $1) }) {
        self.systemAudio = systemAudio
        self.store = store
        self.scheduler = scheduler
        self.permission = permission
        self.makeTap = makeTap
        isEnabled = store.loadUsesVolumeKeys()
    }

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        store.saveUsesVolumeKeys(enabled)
        refresh()
        if needsPermission { requestPermission() }
    }

    func requestPermission() {
        permission.request()
        pollPermission(Self.permissionPolls)
    }

    private func pollPermission(_ remaining: Int) {
        guard remaining > 0, needsPermission else { return poll = nil }
        poll = scheduler.schedule(after: Self.permissionPollInterval) { [weak self] in
            self?.refresh()
            self?.pollPermission(remaining - 1)
        }
    }

    func update(_ outputs: SystemAudioController.Outputs) {
        let hasSoftwareDefault = outputs.softwareDefault != nil
        guard hasSoftwareDefault != self.hasSoftwareDefault else { return }
        self.hasSoftwareDefault = hasSoftwareDefault
        refresh()
    }

    /// The keys are only taken while they have something to do here. Any other time they don't even
    /// go through AudioRouter.
    func refresh() {
        let isTrusted = isEnabled && permission.isTrusted
        if needsPermission != (isEnabled && !isTrusted) { needsPermission = isEnabled && !isTrusted }
        guard isTrusted, hasSoftwareDefault else {
            tap = nil
            restart = nil
            taken = []
            return
        }
        guard tap == nil else { return }
        tap = makeTap({ [weak self] in self?.handle($0) ?? false }, { [weak self] in self?.tapWasDisabled() })
    }

    private func tapWasDisabled() {
        // Not now: this is called from the tap itself.
        restart = scheduler.schedule(after: Self.restartDelay) { [weak self] in
            self?.tap = nil
            self?.refresh()
        }
    }

    /// Whether the press was for a device whose volume is AudioRouter's. This is called from the tap,
    /// so the rest waits: the first step down from 100% makes the routes of every app, and a change
    /// of device can release the tap itself.
    private func handle(_ press: VolumeKeyPress) -> Bool {
        // macOS gets both halves of a press, or neither.
        guard press.isDown else { return taken.remove(press.key) != nil }
        taken.remove(press.key)
        guard let device = systemAudio.outputs.softwareDefault else { return false }
        guard !systemAudio.hasOwnVolume(device) else {
            afterAnswering { [systemAudio] in systemAudio.refreshDevices() }
            return false
        }
        guard canChangeSound() else {
            if !press.isRepeat { afterAnswering { [weak self] in self?.askToChangeSound() } }
            return false
        }
        taken.insert(press.key)
        afterAnswering { [weak self] in self?.apply(press, to: device) }
        return true
    }

    private func afterAnswering(_ action: @escaping @MainActor () -> Void) {
        pending.append(action)
        guard nextTurn == nil else { return }
        nextTurn = scheduler.schedule(after: 0) { [weak self] in
            guard let self else { return }
            nextTurn = nil
            let actions = pending
            pending = []
            for action in actions { action() }
        }
    }

    private func apply(_ press: VolumeKeyPress, to device: OutputDevice) {
        switch press.key {
        case .mute:
            guard !press.isRepeat else { return }
            systemAudio.toggleMute(for: device)
        case .up, .down:
            systemAudio.stepVolume(of: device, up: press.key == .up, fine: press.isFine)
        }
        guard let volume = systemAudio.volume(of: device) else { return }
        showFeedback(device, volume, systemAudio.isMuted(device))
    }
}
