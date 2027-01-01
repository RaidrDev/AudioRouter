import SwiftUI

/// A menu bar extra has no document window or standard Window menu to handle ⌘W.
final class SettingsWindow: NSWindow {
    private static let sharedWindow: SettingsWindow = {
        let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 420),
                                    styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = String(localized: "Settings")
        window.center()
        return window
    }()

    static func show(services: AppServices, updater: UpdaterController, login: LaunchAtLoginController,
                     appList: Binding<PanelAppList>) {
        let window = sharedWindow
        login.refresh()
        if !window.isVisible {
            window.contentView = NSHostingView(rootView: SettingsContent(
                profiles: services.profiles, processes: services.processStore,
                microphone: services.microphone, volumeKeys: services.volumeKeys, updater: updater, login: login, appList: appList)
                .environmentObject(services.routing)
                .environmentObject(services.systemAudio)
                .environment(\.isPanelVisible, true))
        }
        #if SCREENSHOT_MODE
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        #else
        NSApp.activate(ignoringOtherApps: true)
        #endif
        window.orderFrontRegardless()
        window.makeKeyAndOrderFront(nil)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
           event.charactersIgnoringModifiers?.lowercased() == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func close() {
        super.close()
        contentView = nil
    }
}

private struct SettingsContent: View {
    @ObservedObject var profiles: ProfileController
    @ObservedObject var processes: AudioProcessStore
    @ObservedObject var microphone: MicrophoneController
    @ObservedObject var volumeKeys: VolumeKeyController
    @ObservedObject var updater: UpdaterController
    @ObservedObject var login: LaunchAtLoginController
    @Binding var appList: PanelAppList
    @EnvironmentObject private var routing: RoutingManager
    @EnvironmentObject private var systemAudio: SystemAudioController

    @AppStorage("panelTheme") private var theme = PanelTheme.system
    @AppStorage("menuIcon") private var icon = MenuIcon.hifi
    @AppStorage("panelSize") private var size = PanelSize.comfortable

    private enum Page { case general, microphone, profiles, about }
    @State private var page: Page = .general

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                tab(.general, "General", "gearshape")
                tab(.microphone, "Microphone & Shortcuts", "mic")
                tab(.profiles, "Profiles", "slider.horizontal.3")
                tab(.about, "Updates & About", "arrow.triangle.2.circlepath")
            }
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(.bar)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    switch page {
                    case .general:
                        general
                    case .microphone:
                        section("Microphone") {
                            MicrophoneRow(microphone: microphone).padding(.top, 8)
                            Divider()
                            row("Microphone Mute Shortcut", "Mute or unmute the current input from any app.") {
                                Picker("Microphone Mute Shortcut", selection: Binding(
                                    get: { microphone.preference.shortcut }, set: { microphone.setShortcut($0) }
                                )) {
                                    ForEach(MicrophoneShortcut.allCases, id: \.self) { shortcut in
                                        if shortcut == .off { Text("Off").tag(shortcut) }
                                        else { Text(verbatim: shortcut.keys).tag(shortcut) }
                                    }
                                }
                                .labelsHidden()
                                .fixedSize()
                            }
                        }
                        volumeKeysSection
                    case .profiles:
                        section("Profiles") {
                            ProfilesSection(profiles: profiles, microphone: microphone, apps: appList.entries(
                                processes: processes.processes, preferences: routing.preferences))
                        }
                    case .about:
                        section("Updates & About") {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("AudioRouter").font(.headline)
                                    if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                                        Text("Version \(version)").foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Button("Check for Updates…") { updater.checkForUpdates() }
                                    .disabled(!updater.canCheckForUpdates)
                            }
                            .padding(14)
                        }
                    }
                }
                .padding(20)
            }
            Divider()
            HStack {
                Button("AudioRouter Help") { SystemSettings.openHelp() }
                Spacer()
                Button("Quit AudioRouter") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 600, height: 420)
        .background(WindowTheme(theme: theme))
        #if SCREENSHOT_MODE
        .background(ScreenshotBackground())
        #endif
    }

    private var general: some View {
        Group {
            section("General") {
                VStack(spacing: 10) {
                    HStack {
                        Text("Theme").fontWeight(.medium)
                        Spacer()
                        Picker("Theme", selection: $theme) {
                            Text("System").tag(PanelTheme.system)
                            Text("Light").tag(PanelTheme.light)
                            Text("Dark").tag(PanelTheme.dark)
                        }
                        .labelsHidden()
                        .frame(width: 232, alignment: .trailing)
                    }
                    HStack {
                        Text("Menu Bar Icon").fontWeight(.medium)
                        Spacer()
                        Picker("Menu Bar Icon", selection: $icon) {
                            Image(systemName: MenuIcon.hifi.rawValue).accessibilityLabel("Hi-Fi Speaker").tag(MenuIcon.hifi)
                            Image(systemName: MenuIcon.speaker.rawValue).accessibilityLabel("Speaker").tag(MenuIcon.speaker)
                            Image(systemName: MenuIcon.headphones.rawValue).accessibilityLabel("Headphones").tag(MenuIcon.headphones)
                            Image(systemName: MenuIcon.waveform.rawValue).accessibilityLabel("Waveform").tag(MenuIcon.waveform)
                        }
                        .labelsHidden()
                        .frame(width: 232, alignment: .trailing)
                    }
                    HStack {
                        Text("Panel Size").fontWeight(.medium)
                        Spacer()
                        Picker("Panel Size", selection: $size) {
                            Text("Compact").tag(PanelSize.compact)
                            Text("Comfortable").tag(PanelSize.comfortable)
                        }
                        .labelsHidden()
                        .frame(width: 232, alignment: .trailing)
                    }
                }
                .pickerStyle(.segmented)
                .padding(14)
                Divider().padding(.horizontal, 14)
                row("Launch at Login", "Start AudioRouter when you sign in to your Mac.") {
                    Toggle("Launch at Login", isOn: Binding(get: { login.isEnabled }, set: {
                        if $0 != login.isEnabled { login.toggle() }
                    }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                }
                Divider().padding(.horizontal, 14)
                row("When a Device Is Disconnected", "Choose where apps play until their output returns.") {
                    Picker("When a Device Is Disconnected", selection: Binding(
                        get: { routing.fallback }, set: { routing.setFallback($0) }
                    )) {
                        Text("Play on the System Default").tag(FallbackOutput.systemDefault)
                        Text("Stay Silent Until It's Back").tag(FallbackOutput.silence)
                        ForEach(fallbackDevices, id: \.self) { choice in
                            if case .device(_, let name) = choice { Text("Play on \(name)").tag(choice) }
                        }
                    }
                    .labelsHidden()
                    .frame(width: 232, alignment: .trailing)
                }
            }
            section("Privacy") {
                row("System Audio", "Allow AudioRouter to route sound from individual apps.") {
                    Button("Privacy Settings…") { SystemSettings.openAudioCapturePrivacy() }
                }
            }
        }
    }

    private var volumeKeysSection: some View {
        section("Volume Keys") {
            row("Control Monitors and DACs", volumeKeys.needsPermission
                ? "Accessibility access is off, so the keys do nothing here. Turn on AudioRouter under Privacy & Security → Accessibility. The sliders in the panel still work."
                : "Use the keyboard's volume keys when the default output has no volume control of its own. macOS asks for Accessibility access so AudioRouter can receive them. Without it, the sliders in the panel still work.") {
                if volumeKeys.needsPermission {
                    Button("Open Settings…") {
                        volumeKeys.requestPermission()
                        SystemSettings.openAccessibilityPrivacy()
                    }
                }
                Toggle("Control Monitors and DACs", isOn: Binding(get: { volumeKeys.isEnabled }, set: { volumeKeys.setEnabled($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
        }
    }

    private func tab(_ item: Page, _ title: LocalizedStringKey, _ symbol: String) -> some View {
        Button { page = item } label: {
            VStack(spacing: 4) {
                Image(systemName: symbol).font(.system(size: 19)).frame(height: 22)
                Text(title).font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .foregroundStyle(page == item ? Color.accentColor : Color.secondary)
            .background(Color.primary.opacity(page == item ? 0.09 : 0), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(page == item ? .isSelected : [])
    }

    private func section(_ title: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            VStack(spacing: 0, content: content)
                .frame(maxWidth: .infinity)
                .overlay {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(.primary.opacity(0.13), lineWidth: 0.75)
                        .allowsHitTesting(false)
                }
        }
    }

    private func row(_ title: LocalizedStringKey, _ detail: LocalizedStringKey,
                     @ViewBuilder control: () -> some View) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            control()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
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
