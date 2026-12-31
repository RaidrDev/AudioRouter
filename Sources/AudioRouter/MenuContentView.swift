import SwiftUI

struct MenuContentView: View {
    private let services: AppServices
    @ObservedObject private var processStore: AudioProcessStore
    @ObservedObject private var routing: RoutingManager
    @ObservedObject private var systemAudio: SystemAudioController
    @ObservedObject private var microphone: MicrophoneController
    @EnvironmentObject var updater: UpdaterController
    @EnvironmentObject var launchAtLogin: LaunchAtLoginController
    @AppStorage("panelTheme") private var theme = PanelTheme.system
    @AppStorage("panelSize") private var size = PanelSize.comfortable
    @State private var showingInput = false
    @State private var isPanelVisible = false
    /// Apps listed since the panel opened. One back at 100% has nothing to remember, but its row
    /// has to stay: it may be on the way to 105%.
    @State private var appList = PanelAppList()
    @State private var listHeight: CGFloat = 0
    @State private var heightAboveList: CGFloat = 300

    /// `isPanelVisible` is only for rendering the panel outside a window that's on screen.
    init(services: AppServices, isPanelVisible: Bool = false) {
        _isPanelVisible = State(initialValue: isPanelVisible)
        self.services = services
        processStore = services.processStore
        routing = services.routing
        systemAudio = services.systemAudio
        microphone = services.microphone
    }

    private var apps: [AppEntry] {
        appList.entries(processes: processStore.processes, preferences: routing.preferences)
    }

    var body: some View {
        content
            .environmentObject(processStore)
            .environmentObject(routing)
            .environmentObject(systemAudio)
            .environment(\.isPanelVisible, isPanelVisible)
            .onChange(of: apps.map(\.id), initial: true) { _, ids in appList.listedIDs.formUnion(ids) }
            .background(WindowVisibilityReader { visible in
                isPanelVisible = visible
                services.panelVisibilityChanged(visible)
                if visible { appList.listedIDs = [] }
                appList.listedIDs = Set(apps.map(\.id))
                if visible { launchAtLogin.refresh() }
            })
    }

    private var content: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                header
                Divider().opacity(0.65).padding(.horizontal, 14)
                ProfilesSection(profiles: services.profiles, microphone: microphone, apps: apps)
                Divider().opacity(0.65).padding(.horizontal, 14)
                if let version = updater.availableVersion {
                    UpdateRow(version: version) { updater.checkForUpdates() }
                }
                if routing.permission == .denied || routing.permission == .notDetermined {
                    PermissionBanner(status: routing.permission) { routing.requestPermission() }
                }
                if showingInput {
                    inputDevicesSection
                } else {
                    outputDevicesSection
                }
                Divider().opacity(0.65).padding(.horizontal, 14)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heightAboveList = $0 }

            VStack(spacing: 0) { appsSection }
                #if SCREENSHOT_MODE
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { Snapshot.appsHeight = $0 }
                #endif
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 10)
        .frame(width: size.width)
        .panelSurface()
        .background(WindowTheme(theme: theme))
        #if SCREENSHOT_MODE
        // Only set by scripts/snapshots.sh. The real background shows what's behind the
        // window, and there's nothing behind an off-screen render.
        .background(ScreenshotBackground())
        #endif
    }

    private func sectionLabel(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .bold))
            .tracking(0.6)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }

    /// Past this the list scrolls, so the panel never gets taller than the screen, however many
    /// output devices there are above it.
    private var maxListHeight: CGFloat {
        let screen = NSScreen.main?.visibleFrame.height ?? 800
        return max(160, min(480, screen - heightAboveList - 80))
    }

    @ViewBuilder private var appsSection: some View {
        let apps = apps
        HStack(alignment: .bottom) {
            sectionLabel("APPS")
            Spacer()
            AddAppMenu(listedIDs: Set(apps.map(\.id)))
                .padding(.trailing, 14)
                .padding(.bottom, 2)
        }

        if apps.isEmpty {
            Text("No app is playing audio right now. You can add one to set it up before it plays.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 14)
        } else {
            ScrollView {
                rows(for: apps)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight = $0 }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(listHeight, maxListHeight))
        }
    }

    private func rows(for apps: [AppEntry]) -> some View {
        VStack(spacing: 2) {
            ForEach(apps) { app in
                AppRow(app: app, devices: systemAudio.devices) {
                    appList.listedIDs.remove(app.id)
                    routing.forget(app.id)
                }
            }
        }
        .padding(.bottom, 6)
    }

    private var outputDevicesSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(systemAudio.devices) { device in
                OutputDeviceRow(device: device)
            }

            Divider().opacity(0.5).padding(.vertical, 5).padding(.horizontal, 14)

            SystemVolumeRow(symbolName: "bell.fill", label: Text("Sound Effects"), value: Binding(
                get: { systemAudio.alertVolume },
                set: { systemAudio.setAlertVolume($0) }
            ))
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
        .padding(.top, 4)
    }

    private var header: some View {
        HStack(spacing: 7) {
            HStack(spacing: 2) {
                tab(input: false, symbol: "speaker.wave.2.fill", title: "Output")
                tab(input: true, symbol: microphone.muted == true ? "mic.slash.fill" : "mic.fill", title: "Microphone")
            }
            .padding(2)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))

            summary
            settingsButton
        }
        .padding(.horizontal, 10)
        .padding(.top, 9)
        .padding(.bottom, 6)
    }

    private var microphoneWarning: Bool {
        switch microphone.lockState {
        case .disconnected, .paused, .stopped: true
        default: microphone.muteFailed || microphone.shortcutUnavailable
        }
    }

    private func tab(input: Bool, symbol: String, title: LocalizedStringKey) -> some View {
        Button { showingInput = input } label: {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(input && microphone.muted == true ? Color.red :
                                    showingInput == input ? Color.primary : Color.secondary)
                .frame(width: 29, height: 25)
                .background(Color.primary.opacity(showingInput == input ? 0.11 : 0), in: RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .topTrailing) {
                    if input && (microphone.preference.enabled || microphoneWarning) {
                        Image(systemName: microphoneWarning ? "exclamationmark.circle.fill" : "lock.fill")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(microphoneWarning ? Color.orange : Color.accentColor)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(input ? microphoneStatus : Text(verbatim: ""))
        .accessibilityAddTraits(showingInput == input ? .isSelected : [])
    }

    private var microphoneStatus: Text {
        if microphoneWarning { return Text("Check microphone settings") }
        if microphone.muted == true { return Text("Microphone muted") }
        if microphone.lockState == .locked { return Text("Locked") }
        return Text(verbatim: "")
    }

    private var summary: some View {
        let output = systemAudio.devices.first { $0.uid == systemAudio.defaultDeviceUID }?.name
            ?? String(localized: "System Default")
        let input = microphone.current?.name ?? String(localized: "No input device")
        return HStack(spacing: 4) {
            Image(systemName: "speaker.wave.2.fill").accessibilityHidden(true)
            Text(output)
            Text(verbatim: "·").accessibilityHidden(true)
            Image(systemName: "mic.fill").accessibilityHidden(true)
            Text(input)
        }
        .font(.system(size: 10.5, weight: .medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
        .minimumScaleFactor(0.9)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .help(Text(verbatim: "\(output) · \(input)"))
    }

    private var inputDevicesSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            MicrophoneRow(microphone: microphone)
                .padding(.top, 6)
            ForEach(microphone.devices) { device in
                let current = microphone.current?.uid == device.uid
                let locked = microphone.preference.enabled && microphone.preference.uid == device.uid
                Button { microphone.lock(to: locked ? nil : device) } label: {
                    HStack(spacing: 9) {
                        Image(systemName: "mic.fill")
                            .foregroundStyle(current ? Color.white : Color.primary)
                            .frame(width: 28, height: 28)
                            .background(current ? Color.accentColor : Color.primary.opacity(0.08), in: Circle())
                        Text(device.name).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Image(systemName: locked ? "lock.fill" : "lock.open")
                            .foregroundStyle(locked ? Color.accentColor : Color.secondary)
                    }
                    .padding(.vertical, 4)
                    .padding(.horizontal, 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(device.name)
                .accessibilityHint(locked ? "Follow System Input" : "Lock to \(device.name)")
                .accessibilityAddTraits(current ? .isSelected : [])
                .help(locked ? "Follow System Input" : "Lock to \(device.name)")
            }
        }
        .padding(.bottom, 8)
    }

    private var settingsButton: some View {
        Button {
            SettingsWindow.show(services: services, updater: updater, login: launchAtLogin, appList: $appList)
        } label: {
            Image(systemName: "gearshape.fill")
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Settings")
        .help("Settings")
        .keyboardShortcut(",")
    }
}

private struct UpdateRow: View {
    let version: String
    let show: () -> Void

    var body: some View {
        Button(action: show) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Update Available")
                        .font(.system(size: 14, weight: .medium))
                    Text("Version \(version)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct MicrophoneRow: View {
    @ObservedObject var microphone: MicrophoneController

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 9) {
                Image(systemName: microphone.muted == true ? "mic.slash.fill" : "mic.fill")
                    .foregroundStyle(microphone.muted == true ? Color.red : Color.secondary)
                    .frame(width: 14)
                    .accessibilityHidden(true)
                if let current = microphone.current {
                    Text(current.name)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(current.name)
                    Spacer(minLength: 0)
                    if let muted = microphone.muted {
                        Button { microphone.toggleMute() } label: {
                            if muted { Text("Unmute") } else { Text("Mute") }
                        }
                        .accessibilityLabel(muted ? "Unmute \(current.name)" : "Mute \(current.name)")
                        .disabled(microphone.lockState == .restoring)
                    } else {
                        Text("Mute unavailable").foregroundStyle(.secondary)
                    }
                } else {
                    Text("No input device").foregroundStyle(.secondary)
                    Spacer()
                }
                lockMenu
            }
            .font(.system(size: 12.5))
            .controlSize(.small)

            if let name = microphone.preference.name {
                switch microphone.lockState {
                case .disconnected:
                    Text("\(name) is disconnected. Lock resumes when it returns.")
                case .paused:
                    Text("Couldn't switch to \(name). AudioRouter will retry automatically.")
                case .stopped:
                    Text("Stopped trying to switch to \(name). Select it again to retry.")
                case .restoring:
                    Text("Switching to \(name)…")
                default: EmptyView()
                }
            }
            if microphone.shortcutUnavailable {
                Text("Shortcut unavailable. Choose another in Settings.")
            }
            if let warning = microphone.muteWarning {
                Text(warning)
            }
        }
        .font(.system(size: 11))
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 14)
        .padding(.top, 2)
        .padding(.bottom, 9)
    }

    private var lockMenu: some View {
        Menu {
            Button { microphone.lock(to: nil) } label: {
                if microphone.preference.enabled {
                    Text("Follow System Input")
                } else {
                    Label("Follow System Input", systemImage: "checkmark")
                }
            }
            Divider()
            ForEach(microphone.devices) { device in
                Button { microphone.lock(to: device) } label: {
                    if microphone.preference.enabled && device.uid == microphone.preference.uid {
                        Label(device.name, systemImage: "checkmark")
                    } else {
                        Text(device.name)
                    }
                }
            }
        } label: {
            switch microphone.lockState {
            case .off: Label("Lock to…", systemImage: "lock.open")
            case .locked: Label("Locked", systemImage: "lock.fill")
            case .restoring: Label("Locking…", systemImage: "lock")
            case .disconnected, .paused, .stopped: Label("Lock paused", systemImage: "exclamationmark.triangle")
            }
        }
        .fixedSize()
        .help("Locking undoes all input changes, including those in System Settings. Choose another microphone here or select Follow System Input to unlock.")
    }
}

/// Lets an app be set up before it plays anything.
private struct AddAppMenu: View {
    let listedIDs: Set<String>
    @EnvironmentObject var routing: RoutingManager
    /// Reading it rebuilds the list each time the panel opens, with the apps open by then.
    @Environment(\.isPanelVisible) private var isPanelVisible

    var body: some View {
        let openApps = isPanelVisible ? AppCatalog.openApps(excluding: listedIDs) : []
        Menu {
            ForEach(openApps) { app in
                Button(app.name) { routing.add(app.id, name: app.name) }
            }
            Divider()
            Button("Choose App…") {
                AppCatalog.chooseApp { routing.add($0.id, name: $0.name) }
            }
        } label: {
            Label("Add App", systemImage: "plus")
                .font(.system(size: 11))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .controlSize(.small)
        .fixedSize()
        .help("Set up an app before it plays")
    }
}

/// One row per connected output device: tap the leading circle to make it the
/// system default, adjust its own volume/mute independently of whether it's the
/// active device right now (Core Audio exposes both regardless of activity).
private struct OutputDeviceRow: View {
    let device: OutputDevice
    @AppStorage("panelSize") private var size = PanelSize.comfortable

    @EnvironmentObject var systemAudio: SystemAudioController
    @State private var isHovering = false

    private var isDefault: Bool { systemAudio.defaultDeviceUID == device.uid }
    private var isMuted: Bool { systemAudio.deviceMutes[device.uid] ?? false }

    var body: some View {
        let fixedVolumeWidth: CGFloat = size == .compact ? 118 : 150
        HStack(spacing: 9) {
            Button {
                systemAudio.setDefaultDevice(device)
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: device.symbolName)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(isDefault ? Color.white : Color.primary)
                        .frame(width: 28, height: 28)
                        .background(isDefault ? Color.accentColor : Color.primary.opacity(0.08), in: Circle())

                    Text(device.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .minimumScaleFactor(0.85)
                        .frame(width: systemAudio.deviceVolumes[device.uid] == nil ? fixedVolumeWidth : 166, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isDefault ? "\(device.name) is the system's default output" : "Use \(device.name) as the system's default output")
            .accessibilityLabel(device.name)
            .accessibilityHint("Makes it the system's default output")
            .accessibilityAddTraits(isDefault ? .isSelected : [])
            .layoutPriority(1) // The slider takes what the name leaves, not half each.

            if let volume = systemAudio.deviceVolumes[device.uid] {
                MuteButton(name: device.name, isMuted: isMuted) { systemAudio.toggleMute(for: device) }
                    .disabled(systemAudio.deviceMutes[device.uid] == nil)

                let binding = Binding(get: { systemAudio.deviceVolumes[device.uid] ?? volume },
                                      set: { systemAudio.setVolume($0, for: device) })
                FlatSlider(value: binding, label: Text("Volume of \(device.name)"), range: 0...1)
                    .disabled(isMuted)
                    .opacity(isMuted ? 0.35 : 1)

                EditableVolume(value: binding, label: Text("Edit volume for \(device.name)"))
                    .disabled(isMuted)
            } else {
                Spacer(minLength: 0)
                Text("Volume is set on the device")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, size == .compact ? 2 : 5)
        .background(isHovering ? Color.primary.opacity(0.05) : .clear)
        .onHover { isHovering = $0 }
    }
}

private struct MuteButton: View {
    let name: String
    let isMuted: Bool
    var width: CGFloat = 16
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(isMuted ? Color.red : Color.secondary)
                .frame(width: width, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isMuted ? "Unmute \(name)" : "Mute \(name)")
        .accessibilityLabel(isMuted ? "Unmute \(name)" : "Mute \(name)")
    }
}

private struct AppRow: View {
    @AppStorage("panelSize") private var size = PanelSize.comfortable
    let app: AppEntry
    let devices: [OutputDevice]
    let onRemove: () -> Void

    @EnvironmentObject var routing: RoutingManager
    @State private var isHovering = false
    #if SCREENSHOT_MODE
    @Environment(\.snapshotHoveredApp) private var snapshotHoveredApp
    #endif
    private static let iconWidth: CGFloat = 28

    private var preference: AppPreference { routing.preference(for: app.id) }
    private var isMuted: Bool { preference.gain <= 0 }
    private var volumeBinding: Binding<Float> {
        Binding(get: { preference.gain }, set: { routing.setVolume($0, for: app.id) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                LevelMeter { [routing, id = app.id] in routing.meterSample(for: id) }
                    .frame(width: 7, height: 28)
                Image(nsImage: AppIcons.icon(for: app.bundleURL))
                    .resizable()
                    .frame(width: Self.iconWidth, height: Self.iconWidth)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 3) {
                        Text(app.name).fontWeight(.medium)
                        if !app.isPlaying {
                            Image(systemName: "pause.fill").font(.caption2)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Not playing")
                                .help("Not playing")
                        }
                    }
                    if preference.deviceUID != nil {
                        Text(outputName).font(.caption).foregroundStyle(.secondary)
                            .minimumScaleFactor(0.85)
                            .help(outputName)
                    }
                }
                .lineLimit(1)
                .frame(width: 116, alignment: .leading)

                MuteButton(name: app.name, isMuted: isMuted, width: 20) { routing.toggleMute(for: app.id) }
                FlatSlider(value: volumeBinding, label: Text("Volume of \(app.name)"), horizontalScrollOnly: true)
                    #if SCREENSHOT_MODE
                    .environment(\.snapshotHover, snapshotHoveredApp == app.id)
                    #endif
                    .help("The mark is 100%, the app's own volume")

                EditableVolume(value: volumeBinding, label: Text("Edit volume for \(app.name)"), maximum: 200)

                HStack(spacing: 0) {
                    EqualizerButton(app: app)
                    deviceMenu
                }
                if !app.isPlaying {
                    Button(action: onRemove) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Remove \(app.name) and its settings")
                    .accessibilityLabel("Remove \(app.name) and its settings")
                }
            }

            if let notice {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(notice)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if case .failed = routing.states[app.id] {
                        Spacer(minLength: 0)
                        Button("Try Again") { routing.retry(app.id) }
                            .controlSize(.small)
                    }
                }
                .padding(.leading, Self.iconWidth + 10)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, size == .compact ? 3 : 7)
        .background(isHovering ? Color.primary.opacity(0.06) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 6)
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Forget This App's Settings") { routing.forget(app.id) }
                .disabled(routing.preferences[app.id] == nil)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(app.name)
    }

    private var notice: String? {
        switch routing.states[app.id] {
        case .reconnecting(let name):
            return String(localized: "Waiting for \(displayName(name)) to come back…")
        // A boost isn't carried over, and the slider still shows it: say what is really playing.
        case .deviceMissing(let name, .systemDefault) where preference.gain > 1:
            return String(localized: "\(displayName(name)) isn't connected. Playing on the system default at 100% until it's back.")
        case .deviceMissing(let name, .device(let substitute)) where preference.gain > 1:
            return String(localized: "\(displayName(name)) isn't connected. Playing on \(substitute) at 100% until it's back.")
        case .deviceMissing(let name, .systemDefault):
            return String(localized: "\(displayName(name)) isn't connected. Playing on the system default until it's back.")
        case .deviceMissing(let name, .device(let substitute)):
            return String(localized: "\(displayName(name)) isn't connected. Playing on \(substitute) until it's back.")
        case .deviceMissing(let name, .silence):
            return String(localized: "\(displayName(name)) isn't connected. Silent until it's back.")
        case .needsPermission:
            return String(localized: "Waiting for permission to record system audio.")
        case .failed(let message):
            return String(localized: "Couldn't route \(app.name). \(message)")
        case .waitingForSound:
            return String(localized: "Waiting for sound from \(app.name)…")
        case .active, nil:
            return nil
        }
    }

    private func displayName(_ name: String?) -> String { name ?? String(localized: "The chosen device") }

    private var outputName: String {
        guard let uid = preference.deviceUID else { return String(localized: "System Default") }
        return devices.first { $0.uid == uid }?.name ?? displayName(preference.deviceName)
    }

    private var deviceMenu: some View {
        DevicePicker(
            appName: app.name,
            outputName: outputName,
            devices: devices,
            missingDevice: preference.deviceUID.flatMap { uid in
                devices.contains { $0.uid == uid } ? nil : (uid, preference.deviceName)
            },
            selectedUID: Binding(
                get: { preference.deviceUID },
                set: { uid in
                    guard uid != preference.deviceUID else { return }
                    routing.setDevice(devices.first { $0.uid == uid }, for: app.id)
                }
            )
        )
    }
}

private struct DevicePicker: View {
    let appName: String
    let outputName: String
    let devices: [OutputDevice]
    let missingDevice: (uid: String, name: String?)?
    @Binding var selectedUID: String?

    @EnvironmentObject private var systemAudio: SystemAudioController
    @State private var presented = false
    @State private var hovering = false

    var body: some View {
        let symbol = devices.first { $0.uid == (selectedUID ?? systemAudio.defaultDeviceUID) }?.symbolName
        Button { presented.toggle() } label: {
            Image(systemName: symbol ?? "exclamationmark.triangle")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Color.primary.opacity(0.9))
                .frame(width: 29, height: 29)
                .background(Color.primary.opacity(hovering || presented ? 0.09 : 0), in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityValue(Text(verbatim: outputName))
        .help("Output for \(appName)")
        .accessibilityLabel("Output for \(appName)")
        .popover(isPresented: $presented, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Output for \(appName)").font(.headline).padding(6)
                option(nil, "speaker.wave.2", String(localized: "System Default"))
                Divider()
                ViewThatFits(in: .vertical) {
                    choices
                    ScrollView { choices }
                }
                .frame(maxHeight: 300)
            }
            .padding(10)
            .frame(width: 260)
            #if SCREENSHOT_MODE
            .background(ScreenshotBackground())
            #endif
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let missingDevice {
                Text("\(missingDevice.name ?? String(localized: "Unknown device")) (not connected)")
                    .font(.callout).foregroundStyle(.secondary).padding(6)
            }
            ForEach(devices) { device in
                option(device.uid, device.symbolName, device.name)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func option(_ uid: String?, _ symbol: String, _ name: String) -> some View {
        Button {
            selectedUID = uid
            presented = false
        } label: {
            HStack {
                Image(systemName: symbol).frame(width: 20)
                Text(name).lineLimit(2)
                Spacer()
                if uid == selectedUID { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .padding(7)
            .background(Color.accentColor.opacity(uid == selectedUID ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(uid == selectedUID ? .isSelected : [])
    }
}

private struct SystemVolumeRow: View {
    let symbolName: String
    let label: Text
    @Binding var value: Float

    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: symbolName)
                .font(.system(size: 12))
                .frame(width: 28)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            label
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .frame(width: 166, alignment: .leading)
                .accessibilityHidden(true)

            Color.clear.frame(width: 16)

            FlatSlider(value: $value, label: label, range: 0...1)

            EditableVolume(value: $value, label: Text("Edit sound effects volume"))
        }
    }
}

#Preview {
    let services = AppServices()
    MenuContentView(services: services)
        .environmentObject(UpdaterController())
        .environmentObject(LaunchAtLoginController())
        .onAppear { services.start() }
}

private struct EditableVolume: View {
    @Binding var value: Float
    let label: Text
    var maximum = 100
    @Environment(\.isEnabled) private var enabled
    @State private var draft: VolumeEdit?

    var body: some View {
        let percent = Int((value * 100).rounded())
        Group {
            if let draft {
                PercentField(initial: draft.initialText, onFinish: finish)
                    .accessibilityLabel(label)
            } else {
                Button { draft = VolumeEdit(original: value) } label: {
                    Text("\(percent)%")
                        .font(.system(size: 11, weight: value > 1 ? .bold : .regular))
                        .monospacedDigit()
                        .foregroundStyle(value > 1 ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(value > 1 ? Color.orange.opacity(0.24) : .clear, in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(label)
                .accessibilityValue(Text("\(percent)%"))
            }
        }
        .frame(width: 39, height: 21)
        .onChange(of: value) { draft = nil }
        .onChange(of: enabled) { if !enabled { draft = nil } }
    }

    private func finish(_ text: String?) {
        guard let draft else { return }
        self.draft = nil
        if enabled, let parsed = draft.result(text, current: value, maximum: maximum) {
            value = parsed
        }
    }
}

/// Keep selection and Escape local to the field editor, including on macOS 14.
private struct PercentField: NSViewRepresentable {
    let initial: String
    let onFinish: (String?) -> Void
    @Environment(\.isPanelVisible) private var visible

    func makeNSView(context: Context) -> Field {
        let field = Field(string: initial)
        field.controlSize = .small
        field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        field.alignment = .center
        field.usesSingleLineMode = true
        field.delegate = field
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.onFinish = onFinish
        if !visible {
            Task { @MainActor in field.commit() }
        }
    }

    final class Field: NSTextField, NSTextFieldDelegate {
        var onFinish: ((String?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            Task { @MainActor [weak self] in
                guard let self, window?.makeFirstResponder(self) == true else { return }
                currentEditor()?.selectAll(nil)
            }
        }

        func commit() {
            onFinish?(currentEditor()?.string ?? stringValue)
        }

        func controlTextDidEndEditing(_ notification: Notification) { commit() }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(cancelOperation(_:)): onFinish?(nil)
            case #selector(insertNewline(_:)): commit()
            default: return false
            }
            return true
        }
    }
}
