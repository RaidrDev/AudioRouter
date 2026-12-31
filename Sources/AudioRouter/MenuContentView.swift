import SwiftUI

struct MenuContentView: View {
    private let services: AppServices
    @ObservedObject private var processStore: AudioProcessStore
    @ObservedObject private var routing: RoutingManager
    @ObservedObject private var systemAudio: SystemAudioController
    @ObservedObject private var microphone: MicrophoneController
    @ObservedObject private var volumeKeys: VolumeKeyController
    @EnvironmentObject var updater: UpdaterController
    @EnvironmentObject var launchAtLogin: LaunchAtLoginController
    @State private var isPanelVisible = false
    /// Apps listed since the panel opened. One back at 100% has nothing to remember, but its row
    /// has to stay: it may be on the way to 105%.
    @State private var listedIDs: Set<String> = []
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
        volumeKeys = services.volumeKeys
    }

    private var apps: [AppEntry] {
        AppEntry.list(processes: processStore.processes, preferences: routing.preferences, keeping: listedIDs)
    }

    var body: some View {
        content
            .environmentObject(processStore)
            .environmentObject(routing)
            .environmentObject(systemAudio)
            .environment(\.isPanelVisible, isPanelVisible)
            .onChange(of: apps.map(\.id), initial: true) { _, ids in listedIDs.formUnion(ids) }
            .background(WindowVisibilityReader { visible in
                isPanelVisible = visible
                services.panelVisibilityChanged(visible)
                if visible { listedIDs = [] }
                listedIDs = Set(apps.map(\.id))
                if visible { launchAtLogin.refresh() }
            })
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                header

                Divider().opacity(0.5)

                ProfilesSection(profiles: services.profiles, microphone: microphone, apps: apps)

                Divider().opacity(0.5)

                if let version = updater.availableVersion {
                    UpdateRow(version: version) { updater.checkForUpdates() }
                    Divider().opacity(0.5)
                }

                outputDevicesSection

                Divider().opacity(0.5)

                sectionLabel("MICROPHONE")
                MicrophoneRow(microphone: microphone)

                Divider().opacity(0.5)

                if routing.permission == .denied || routing.permission == .notDetermined {
                    PermissionBanner(status: routing.permission) { routing.requestPermission() }
                    Divider().opacity(0.5)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heightAboveList = $0 }

            appsSection

        }
        .padding(.bottom, 4)
        .frame(width: 460)
        #if SCREENSHOT_MODE
        // Only set by scripts/snapshots.sh. The real background shows what's behind the
        // window, and there's nothing behind an off-screen render.
        .background(ScreenshotBackground())
        #else
        .background(VisualEffectView())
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
                    listedIDs.remove(app.id)
                    routing.forget(app.id)
                }
            }
        }
        .padding(.bottom, 6)
    }

    private var outputDevicesSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionLabel("OUTPUT DEVICES")

            ForEach(systemAudio.devices) { device in
                OutputDeviceRow(device: device)
            }

            Divider().opacity(0.4).padding(.vertical, 6).padding(.horizontal, 14)

            SystemVolumeRow(symbolName: "bolt.fill", label: Text("Sound Effects"), value: Binding(
                get: { systemAudio.alertVolume },
                set: { systemAudio.setAlertVolume($0) }
            ))
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
        .padding(.top, 4)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "hifispeaker.fill")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("AudioRouter")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
            settingsMenu
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 5)
    }

    private var settingsMenu: some View {
        Menu {
            Button {
                launchAtLogin.toggle()
            } label: {
                if launchAtLogin.isEnabled {
                    Label("Launch at Login", systemImage: "checkmark")
                } else {
                    Text("Launch at Login")
                }
            }

            VolumeKeysMenu(volumeKeys: volumeKeys)

            Menu("Microphone Mute Shortcut") {
                Picker("Microphone Mute Shortcut", selection: Binding(
                    get: { microphone.preference.shortcut }, set: { microphone.setShortcut($0) }
                )) {
                    ForEach(MicrophoneShortcut.allCases, id: \.self) { shortcut in
                        if shortcut == .off {
                            Text("Off").tag(shortcut)
                        } else {
                            Text(verbatim: shortcut.keys).tag(shortcut)
                        }
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }

            Menu("When a Device Is Disconnected") {
                Picker("When a Device Is Disconnected", selection: Binding(get: { routing.fallback }, set: { routing.setFallback($0) })) {
                    Text("Play on the System Default").tag(FallbackOutput.systemDefault)
                    Text("Stay Silent Until It's Back").tag(FallbackOutput.silence)
                    ForEach(fallbackDevices, id: \.self) { choice in
                        if case .device(_, let name) = choice { Text("Play on \(name)").tag(choice) }
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }

            Divider()

            Button("Privacy Settings…") {
                SystemSettings.openAudioCapturePrivacy()
            }
            Button("Check for Updates…") { updater.checkForUpdates() }
                .disabled(!updater.canCheckForUpdates)
            Button("AudioRouter Help") { SystemSettings.openHelp() }

            Divider()

            Button("Quit AudioRouter") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        } label: {
            Image(systemName: "gearshape.fill")
                .frame(width: 26, height: 26)
                .accessibilityLabel("Settings")
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Settings")
    }

    /// The connected devices, plus the chosen one even if it's away.
    private var fallbackDevices: [FallbackOutput] {
        var choices = systemAudio.devices.map { FallbackOutput.device(uid: $0.uid, name: $0.name) }
        if case .device(let uid, _) = routing.fallback {
            // Same device, maybe renamed since: keep the saved value so it shows as selected.
            choices.removeAll { if case .device(uid, _) = $0 { true } else { false } }
            choices.append(routing.fallback)
        }
        return choices
    }
}

/// The volume keys are optional, and so is the permission they take.
private struct VolumeKeysMenu: View {
    @ObservedObject var volumeKeys: VolumeKeyController

    var body: some View {
        Button {
            volumeKeys.setEnabled(!volumeKeys.isEnabled)
        } label: {
            if volumeKeys.isEnabled {
                Label("Volume Keys Control Monitors and DACs", systemImage: "checkmark")
            } else {
                Text("Volume Keys Control Monitors and DACs")
            }
        }
        if volumeKeys.needsPermission {
            Button("Allow Accessibility Access for the Keys…") {
                volumeKeys.requestPermission()
                SystemSettings.openAccessibilityPrivacy()
            }
        }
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
                        .font(.system(size: 13, weight: .medium))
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

private struct MicrophoneRow: View {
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

    @EnvironmentObject var systemAudio: SystemAudioController
    @State private var isHovering = false

    private var isDefault: Bool { systemAudio.defaultDeviceUID == device.uid }
    private var isMuted: Bool { systemAudio.deviceMutes[device.uid] ?? false }

    var body: some View {
        HStack(spacing: 9) {
            Button {
                systemAudio.setDefaultDevice(device)
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: isDefault ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 13))
                        .foregroundStyle(isDefault ? Color.accentColor : Color.secondary.opacity(0.5))

                    Image(systemName: device.symbolName)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(width: 15)

                    Text(device.name)
                        .font(.system(size: 12.5))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 170, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isDefault ? "\(device.name) is the system's default output" : "Use \(device.name) as the system's default output")
            .accessibilityLabel(device.name)
            .accessibilityHint("Makes it the system's default output")
            .accessibilityAddTraits(isDefault ? .isSelected : [])
            .layoutPriority(1) // The slider takes what the name leaves, not half each.

            Spacer(minLength: 6)

            if let volume = systemAudio.deviceVolumes[device.uid] {
                MuteButton(name: device.name, isMuted: isMuted) { systemAudio.toggleMute(for: device) }
                    .disabled(systemAudio.deviceMutes[device.uid] == nil)

                FlatSlider(value: Binding(get: { volume }, set: { systemAudio.setVolume($0, for: device) }),
                           label: Text("Volume of \(device.name)"), range: 0...1)
                    .disabled(isMuted)
                    .opacity(isMuted ? 0.35 : 1)

                Text("\(Int((volume * 100).rounded()))%")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 32, alignment: .trailing)
                    .accessibilityHidden(true)
            } else {
                Text("Volume is set on the device")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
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
    let app: AppEntry
    let devices: [OutputDevice]
    let onRemove: () -> Void

    @EnvironmentObject var routing: RoutingManager
    @State private var isHovering = false
    private static let iconWidth: CGFloat = 24

    private var preference: AppPreference { routing.preference(for: app.id) }
    private var isMuted: Bool { preference.gain <= 0 }
    private var volumeBinding: Binding<Float> {
        Binding(get: { preference.gain }, set: { routing.setVolume($0, for: app.id) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(nsImage: AppIcons.icon(for: app.bundleURL))
                    .resizable()
                    .frame(width: Self.iconWidth, height: Self.iconWidth)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .accessibilityHidden(true)

                Text(app.name)
                    .font(.system(size: 13))
                    .lineLimit(1)

                if !app.isPlaying {
                    Text("Not playing")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize()
                }

                Spacer(minLength: 8)

                deviceMenu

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

            HStack(spacing: 10) {
                // As wide as the icon above, so the slider starts where the name does.
                MuteButton(name: app.name, isMuted: isMuted, width: Self.iconWidth) { routing.toggleMute(for: app.id) }

                FlatSlider(value: volumeBinding, label: Text("Volume of \(app.name)"))
                    .help("The mark is 100%, the app's own volume")

                Text("\(Int((preference.gain * 100).rounded()))%")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 34, alignment: .trailing)
                    .accessibilityHidden(true)

                LevelMeter { [routing, id = app.id] in routing.level(for: id) }
                    .frame(width: 7, height: 14)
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
        .padding(.vertical, 7)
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

    private var deviceMenu: some View {
        DevicePicker(
            appName: app.name,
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

/// Plain, native macOS pop-up button (`NSPopUpButton` under the hood) — no custom
/// drawing at all, so it renders exactly like every other dropdown in the system.
private struct DevicePicker: View {
    let appName: String
    let devices: [OutputDevice]
    let missingDevice: (uid: String, name: String?)?
    @Binding var selectedUID: String?

    var body: some View {
        Picker("Output for \(appName)", selection: $selectedUID) {
            Text("System Default").tag(String?.none)
            if let missingDevice {
                Text("\(missingDevice.name ?? String(localized: "Unknown device")) (not connected)").tag(Optional(missingDevice.uid))
            }
            ForEach(devices) { device in
                Text(device.name).tag(Optional(device.uid))
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .controlSize(.small)
        // As wide as the name needs, up to what leaves room for the app's.
        .frame(maxWidth: 220, alignment: .trailing)
        .fixedSize(horizontal: !hasLongName, vertical: true)
    }

    private var hasLongName: Bool {
        (devices.first { $0.uid == selectedUID }?.name ?? missingDevice?.name ?? "").count > 24
    }
}

private struct SystemVolumeRow: View {
    let symbolName: String
    let label: Text
    @Binding var value: Float

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbolName)
                .font(.system(size: 12))
                .frame(width: 15)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            label
                .font(.system(size: 12.5))
                .lineLimit(1)
                .frame(maxWidth: 130, alignment: .leading)
                .accessibilityHidden(true)

            Spacer(minLength: 6)

            FlatSlider(value: $value, label: label, range: 0...1)

            Text("\(Int((value * 100).rounded()))%")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 32, alignment: .trailing)
                .accessibilityHidden(true)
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
