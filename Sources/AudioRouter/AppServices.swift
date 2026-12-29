import AppKit
import Carbon
import Combine

/// Owns everything that has to work whether or not the panel is ever opened.
@MainActor
final class AppServices {
    let processStore: AudioProcessStore
    let systemAudio: SystemAudioController
    let microphone: MicrophoneController
    let routing: RoutingManager
    private var subscriptions = Set<AnyCancellable>()
    private var isStarted = false

    init(processStore: AudioProcessStore = AudioProcessStore(),
         systemAudio: SystemAudioController = SystemAudioController(),
         microphone: MicrophoneController = MicrophoneController(),
         routing: RoutingManager = RoutingManager()) {
        self.processStore = processStore
        self.systemAudio = systemAudio
        self.microphone = microphone
        self.routing = routing
    }

    /// Safe to call any number of times; only the first does anything.
    func start() {
        guard !isStarted else { return }
        isStarted = true

        // Devices first: with them known, the first list of apps can be routed right away.
        systemAudio.start()
        microphone.start()
        systemAudio.$outputs
            .sink { [routing] in routing.update(devices: $0.devices, defaultDeviceUID: $0.defaultUID) }
            .store(in: &subscriptions)
        processStore.start()
        processStore.$processes
            .sink { [routing] in routing.update(processes: $0) }
            .store(in: &subscriptions)
        routing.requestPermissionIfRoutesNeedIt()

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.publisher(for: NSWorkspace.willSleepNotification)
            .sink { [routing] _ in MainActor.assumeIsolated { routing.systemWillSleep() } }
            .store(in: &subscriptions)
        workspace.publisher(for: NSWorkspace.didWakeNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.didWake() } }
            .store(in: &subscriptions)
    }

    private func didWake() {
        microphone.systemDidWake()
        systemAudio.refreshDevices()
        processStore.refresh()
        routing.systemDidWake()
    }

    func panelVisibilityChanged(_ visible: Bool) {
        systemAudio.setPanelVisible(visible)
        if visible {
            microphone.readInputs()
            processStore.refresh()
            routing.refreshPermission()
        }
    }
}

/// Never hold up an unattended quit for a microphone prompt. In particular,
/// leave mute alone rather than attempting an unmute that could veto logout.
enum QuitPolicy {
    static func reply(to event: NSAppleEventDescriptor?, relaunching: Bool,
                      hasMuteChanges: Bool) -> NSApplication.TerminateReply {
        guard hasMuteChanges, !relaunching else { return .terminateNow }
        let key = AEKeyword(kAEQuitReason)
        if let event, event.eventID == AEEventID(kAEQuitApplication),
           let reason = (event.paramDescriptor(forKeyword: key) ?? event.attributeDescriptor(forKeyword: key))?.enumCodeValue {
            switch reason {
            case OSType(kAEShutDown), OSType(kAERestart), OSType(kAEReallyLogOut), OSType(kAELogOut):
                return .terminateNow
            default:
                break
            }
        }
        return .terminateLater
    }
}
