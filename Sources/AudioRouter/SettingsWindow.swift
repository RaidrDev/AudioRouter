import SwiftUI

/// A menu bar extra has no document window or standard Window menu to handle ⌘W.
final class SettingsWindow: NSWindow {
    private static let sharedWindow: SettingsWindow = {
        let window = SettingsWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 345),
                                    styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = String(localized: "Settings")
        window.center()
        return window
    }()

    static func show(services: AppServices, updater: UpdaterController, login: LaunchAtLoginController) {
        let window = sharedWindow
        login.refresh()
        if !window.isVisible {
            window.contentView = NSHostingView(rootView: SettingsContent(
                profiles: services.profiles, processes: services.processStore,
                microphone: services.microphone, updater: updater, login: login)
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
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "w" {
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
    @ObservedObject var updater: UpdaterController
    @ObservedObject var login: LaunchAtLoginController
    @EnvironmentObject private var routing: RoutingManager
    @EnvironmentObject private var systemAudio: SystemAudioController
    @Environment(\.colorScheme) private var scheme

    private enum Page { case general, microphone, profiles, about }
    @State private var page: Page = .general

    var body: some View {
        VStack(spacing: 16) {
            Picker("Settings", selection: $page) {
                Text("General").tag(Page.general)
                Text("Microphone & Shortcuts").tag(Page.microphone)
                Text("Profiles").tag(Page.profiles)
                Text("Updates & About").tag(Page.about)
            }
            .labelsHidden()
            .pickerStyle(.segmented)

            Form {
                switch page {
                case .general:
                    Toggle("Launch at Login", isOn: Binding(get: { login.isEnabled }, set: {
                        if $0 != login.isEnabled { login.toggle() }
                    }))
                    .toggleStyle(.switch)
                    Picker("When a Device Is Disconnected", selection: Binding(
                        get: { routing.fallback }, set: { routing.setFallback($0) }
                    )) {
                        Text("Play on the System Default").tag(FallbackOutput.systemDefault)
                        Text("Stay Silent Until It's Back").tag(FallbackOutput.silence)
                        ForEach(fallbackDevices, id: \.self) { choice in
                            if case .device(_, let name) = choice { Text("Play on \(name)").tag(choice) }
                        }
                    }
                    Button("Privacy Settings…") { SystemSettings.openAudioCapturePrivacy() }
                case .microphone:
                    MicrophoneRow(microphone: microphone)
                    Picker("Microphone Mute Shortcut", selection: Binding(
                        get: { microphone.preference.shortcut }, set: { microphone.setShortcut($0) }
                    )) {
                        ForEach(MicrophoneShortcut.allCases, id: \.self) { shortcut in
                            if shortcut == .off { Text("Off").tag(shortcut) }
                            else { Text(verbatim: shortcut.keys).tag(shortcut) }
                        }
                    }
                case .profiles:
                    ProfilesSection(profiles: profiles, microphone: microphone, apps: AppEntry.list(
                        processes: processes.processes, preferences: routing.preferences))
                case .about:
                    LabeledContent("AudioRouter") {
                        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                            Text("Version \(version)")
                        }
                    }
                    Button("Check for Updates…") { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .panelSurface(scheme)

            HStack {
                Button("AudioRouter Help") { SystemSettings.openHelp() }
                Spacer()
                Button("Quit AudioRouter") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
        }
        .padding(20)
        .frame(width: 580, height: 345)
        #if SCREENSHOT_MODE
        .background(ScreenshotBackground())
        #endif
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
