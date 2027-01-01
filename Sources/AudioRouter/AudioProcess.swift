import AppKit
import AudioToolbox

struct AudioProcess: Identifiable, Hashable {
    /// `app`: a real, user-facing application (or one/more helper/renderer subprocesses we
    /// traced back to a parent .app, e.g. a Chromium GPU/audio helper).
    /// `system`: a background daemon/XPC service with no owning .app bundle
    /// (e.g. com.apple.audio.SystemSoundServer-xpc) — not useful to route per-app.
    enum Kind { case app, system }

    /// Stable grouping key: bundle ID when available, else the bundle path, else "pid:<n>".
    let id: String
    /// All Core Audio process objects that belong to this app (a browser may have several
    /// helper processes producing audio at once; they're tapped together as one unit).
    let objectIDs: [AudioObjectID]
    let pids: [pid_t]
    let name: String
    let bundleURL: URL?
    let isRunningAudio: Bool
    let kind: Kind
    /// The devices the app itself is playing on right now, whatever its route.
    var outputDeviceIDs: [AudioObjectID] = []
    var playsAlerts = false
}

/// Who an audio process belongs to. Never changes while the process is alive, so it's
/// looked up once per process instead of on every refresh.
struct ProcessIdentity: Hashable {
    var key: String
    var name: String
    var bundleURL: URL?
    var kind: AudioProcess.Kind
    /// It's macOS's own service for alert sounds.
    var playsAlerts = false
}

@MainActor
protocol AudioProcessSource: AnyObject {
    func objectIDs() -> [AudioObjectID]?
    func pid(of objectID: AudioObjectID) -> pid_t?
    func identity(of objectID: AudioObjectID, pid: pid_t) -> ProcessIdentity
    func isPlaying(_ objectID: AudioObjectID) -> Bool
    func outputDevices(of objectID: AudioObjectID) -> [AudioObjectID]
    func observeProcessList(_ handler: @escaping @MainActor () -> Void) -> AnyObject?
    func observeActivity(of objectID: AudioObjectID, _ handler: @escaping @MainActor () -> Void) -> AnyObject?
    func observeApplications(_ handler: @escaping @MainActor () -> Void) -> AnyObject?
}

/// The apps that can play audio right now. Driven by Core Audio notifications; the slow timer
/// is only a safety net in case one is missed.
@MainActor
final class AudioProcessStore: ObservableObject {
    @Published private(set) var processes: [AudioProcess] = []

    static let safetyInterval: TimeInterval = 5

    private struct Known {
        let pid: pid_t
        var identity: ProcessIdentity
        let listener: AnyObject?
    }

    private let source: any AudioProcessSource
    private let scheduler: any Scheduling
    private var known: [AudioObjectID: Known] = [:]
    private var listeners: [AnyObject] = []
    private var safetyRefresh: ScheduledAction?
    private var isStarted = false
    private lazy var refreshSoon = Coalescer(scheduler: scheduler, delay: 0.02) { [weak self] in self?.refresh() }

    init(source: any AudioProcessSource = CoreAudioProcessSource(), scheduler: any Scheduling = SystemScheduler()) {
        self.source = source
        self.scheduler = scheduler
    }

    /// Safe to call any number of times; only the first does anything.
    func start() {
        guard !isStarted else { return }
        isStarted = true
        listeners = [
            source.observeProcessList { [weak self] in self?.refreshSoon.trigger() },
            source.observeApplications { [weak self] in self?.applicationsChanged() },
        ].compactMap { $0 }
        refresh()
        scheduleSafetyRefresh()
    }

    private func scheduleSafetyRefresh() {
        safetyRefresh = scheduler.schedule(after: Self.safetyInterval) { [weak self] in
            self?.refresh()
            self?.scheduleSafetyRefresh()
        }
    }

    private func applicationsChanged() {
        // An audio process can show up before the app that owns it, so give the ones we
        // couldn't attribute another chance.
        known = known.filter { $0.value.identity.kind == .app }
        refreshSoon.trigger()
    }

    func refresh() {
        guard let objectIDs = source.objectIDs() else { return }

        var stillKnown: [AudioObjectID: Known] = [:]
        var groups: [String: [(objectID: AudioObjectID, known: Known)]] = [:]
        for objectID in objectIDs {
            guard let entry = known[objectID] ?? discover(objectID) else { continue }
            stillKnown[objectID] = entry
            groups[entry.identity.key, default: []].append((objectID, entry))
        }
        known = stillKnown

        let updated = groups.map { key, members in
            let identity = members[0].known.identity
            return AudioProcess(
                id: key,
                objectIDs: members.map(\.objectID).sorted(),
                pids: members.map(\.known.pid).sorted(),
                name: identity.name,
                bundleURL: identity.bundleURL,
                isRunningAudio: members.contains { source.isPlaying($0.objectID) },
                kind: identity.kind,
                outputDeviceIDs: Set(members.flatMap { source.outputDevices(of: $0.objectID) }).sorted(),
                playsAlerts: identity.playsAlerts
            )
        }
        .sorted { lhs, rhs in
            if lhs.isRunningAudio != rhs.isRunningAudio { return lhs.isRunningAudio }
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }

        if updated != processes { processes = updated }
    }

    private func discover(_ objectID: AudioObjectID) -> Known? {
        // Not AudioRouter itself: it would be looked up again, and observed again, on every refresh.
        guard let pid = source.pid(of: objectID), pid > 0, pid != getpid() else { return nil }
        return Known(
            pid: pid,
            identity: source.identity(of: objectID, pid: pid),
            listener: source.observeActivity(of: objectID) { [weak self] in self?.refreshSoon.trigger() }
        )
    }
}

@MainActor
final class CoreAudioProcessSource: AudioProcessSource {
    func objectIDs() -> [AudioObjectID]? { try? SystemAudioObject.processObjectList() }

    func pid(of objectID: AudioObjectID) -> pid_t? { objectID.readPID(kAudioProcessPropertyPID) }

    func isPlaying(_ objectID: AudioObjectID) -> Bool { objectID.readBool(kAudioProcessPropertyIsRunningOutput) }

    func outputDevices(of objectID: AudioObjectID) -> [AudioObjectID] {
        (try? objectID.readArray(kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput, elementType: AudioObjectID.self, context: "processDevices")) ?? []
    }

    func observeProcessList(_ handler: @escaping @MainActor () -> Void) -> AnyObject? {
        PropertyListener(.systemObject, kAudioHardwarePropertyProcessObjectList, handler: handler)
    }

    /// macOS doesn't send notifications for `IsRunningOutput` itself (checked on 15.6). It does
    /// for `IsRunning`, and for the list of output devices when an app that was already
    /// recording starts to play too.
    func observeActivity(of objectID: AudioObjectID, _ handler: @escaping @MainActor () -> Void) -> AnyObject? {
        [
            PropertyListener(objectID, kAudioProcessPropertyIsRunning, handler: handler),
            PropertyListener(objectID, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput, handler: handler),
        ].compactMap { $0 } as NSArray
    }

    func observeApplications(_ handler: @escaping @MainActor () -> Void) -> AnyObject? {
        NotificationObserver(center: NSWorkspace.shared.notificationCenter, names: [
            NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
        ], handler: handler)
    }

    func identity(of objectID: AudioObjectID, pid: pid_t) -> ProcessIdentity {
        if let app = NSRunningApplication(processIdentifier: pid) {
            return identity(of: app, fallbackName: app.localizedName ?? "PID \(pid)", pid: pid)
        }
        if let appURL = Self.outermostAppBundle(forPID: pid) {
            // Helper/renderer subprocess (browsers spawn one per tab/audio service): fold
            // it into the same entry as its owning app instead of showing it separately.
            let bundle = Bundle(url: appURL)
            return ProcessIdentity(
                key: bundle?.bundleIdentifier ?? appURL.path,
                name: (bundle?.infoDictionary?["CFBundleName"] as? String) ?? appURL.deletingPathExtension().lastPathComponent,
                bundleURL: appURL,
                kind: .app
            )
        }
        let rawBundleID = objectID.readString(kAudioProcessPropertyBundleID)
        let rawName = Self.processName(forPID: pid) ?? rawBundleID ?? "PID \(pid)"
        // Apple's own auxiliary processes (e.g. "Safari Graphics", "Safari Web
        // Content") aren't nested inside the parent .app bundle like Chromium
        // helpers are — they're separate XPC services — so match them to their
        // owning app by name prefix instead.
        if let owner = NSWorkspace.shared.runningApplications.first(where: { app in
            guard let appName = app.localizedName, !appName.isEmpty else { return false }
            return rawName.hasPrefix(appName + " ")
        }) {
            return identity(of: owner, fallbackName: rawName, pid: pid)
        }
        return ProcessIdentity(key: "pid:\(pid)", name: rawName, bundleURL: nil, kind: .system, playsAlerts: Self.isAlertService(rawBundleID))
    }

    /// Its path and name can't be read, because it belongs to another user. Core Audio still gives
    /// this, which has changed between versions of macOS.
    nonisolated static func isAlertService(_ bundleID: String?) -> Bool {
        bundleID == "systemsoundserverd" || bundleID?.hasPrefix("com.apple.audio.SystemSoundServer") == true
    }

    private func identity(of app: NSRunningApplication, fallbackName: String, pid: pid_t) -> ProcessIdentity {
        ProcessIdentity(
            key: app.bundleIdentifier ?? app.bundleURL?.path ?? "pid:\(pid)",
            name: app.localizedName ?? fallbackName,
            bundleURL: app.bundleURL,
            kind: .app
        )
    }

    private static func processName(forPID pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)), as: UTF8.self)
    }

    /// Climbs from the process's executable up to the outermost `.app` bundle it lives
    /// inside. Helper/renderer executables sit several levels deep
    /// (`Brave Browser.app/Contents/Frameworks/.../Helpers/Brave Browser Helper (Renderer).app/...`),
    /// so we keep climbing past the first `.app` we find and return the last (outermost) one.
    private static func outermostAppBundle(forPID pid: pid_t) -> URL? {
        var buffer = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let executableURL = URL(fileURLWithPath: String(decoding: buffer.prefix(Int(length)), as: UTF8.self))

        var outermost: URL?
        var url = executableURL.deletingLastPathComponent()
        for _ in 0..<12 {
            if url.pathExtension == "app" { outermost = url }
            let parent = url.deletingLastPathComponent()
            if parent == url { break }
            url = parent
        }
        return outermost
    }
}

/// Observes notifications for as long as it is alive.
final class NotificationObserver {
    private let center: NotificationCenter
    private let tokens: [any NSObjectProtocol]

    init(center: NotificationCenter, names: [Notification.Name], object: AnyObject? = nil, handler: @escaping @MainActor () -> Void) {
        self.center = center
        tokens = names.map { name in
            center.addObserver(forName: name, object: object, queue: .main) { _ in MainActor.assumeIsolated { handler() } }
        }
    }

    deinit { tokens.forEach(center.removeObserver) }
}
