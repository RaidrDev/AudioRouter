import SwiftUI

struct MenuContentView: View {
    private let services: AppServices
    @ObservedObject private var processStore: AudioProcessStore
    @ObservedObject private var routing: RoutingManager
    @ObservedObject private var systemAudio: SystemAudioController
    @EnvironmentObject var updater: UpdaterController
    @EnvironmentObject var launchAtLogin: LaunchAtLoginController
    @State private var isPanelVisible = false

    init(services: AppServices) {
        self.services = services
        processStore = services.processStore
        routing = services.routing
        systemAudio = services.systemAudio
    }

    private var audioProcesses: [AudioProcess] {
        processStore.processes.filter { $0.kind == .app && ($0.isRunningAudio || routing.preferences[$0.id] != nil) }
    }

    var body: some View {
        content
            .environmentObject(processStore)
            .environmentObject(routing)
            .environmentObject(systemAudio)
            .environment(\.isPanelVisible, isPanelVisible)
            .background(WindowVisibilityReader { visible in
                isPanelVisible = visible
                services.panelVisibilityChanged(visible)
                if visible { launchAtLogin.refresh() }
            })
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            Divider().opacity(0.5)

            outputDevicesSection

            Divider().opacity(0.5)

            if routing.permission == .denied || routing.permission == .notDetermined {
                PermissionBanner(status: routing.permission) { routing.requestPermission() }
                Divider().opacity(0.5)
            }

            sectionLabel("APPS")

            if audioProcesses.isEmpty {
                Text("No app is playing audio right now.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 14)
            } else {
                VStack(spacing: 2) {
                    ForEach(audioProcesses) { process in
                        AppRow(process: process, devices: systemAudio.devices)
                    }
                }
                .padding(.bottom, 6)
            }

            Divider().opacity(0.5)

            footer
        }
        .frame(width: 460)
        #if SCREENSHOT_MODE
        // Build with `OTHER_SWIFT_FLAGS='-DSCREENSHOT_MODE'` for a solid background
        // instead of real vibrancy — screenshot tools don't composite the live blur
        // reliably, so this swaps in a flat approximation just for taking clean
        // marketing screenshots. Never used for real Debug/Release builds.
        .background(Color(red: 0.075, green: 0.075, blue: 0.09))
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
    }

    private var outputDevicesSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            sectionLabel("OUTPUT DEVICES")

            ForEach(systemAudio.devices) { device in
                OutputDeviceRow(device: device)
            }

            Divider().opacity(0.4).padding(.vertical, 6).padding(.horizontal, 14)

            SystemVolumeRow(symbolName: "bolt.fill", label: "Sound Effects", value: Binding(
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
            Text("AudioRouter")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            settingsMenu

            HoverIconButton(systemName: "arrow.down.circle", help: "Check for Updates…") {
                updater.checkForUpdates()
            }
            .disabled(!updater.canCheckForUpdates)
            .opacity(updater.canCheckForUpdates ? 1 : 0.4)

            Spacer()

            HoverIconButton(systemName: "power", help: "Quit") {
                NSApplication.shared.terminate(nil)
            }
        }
        .foregroundStyle(.secondary)
        .font(.system(size: 13))
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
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

            Divider()

            Button("Privacy Settings…") {
                SystemSettings.openAudioCapturePrivacy()
            }
        } label: {
            Image(systemName: "gearshape.fill")
                .frame(width: 26, height: 26)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
    }
}

private struct HoverIconButton: View {
    let systemName: String
    let help: String
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .frame(width: 26, height: 26)
                .background(isHovering ? Color.white.opacity(0.12) : .clear)
                .clipShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { isHovering = $0 }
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
                Image(systemName: isDefault ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 13))
                    .foregroundStyle(isDefault ? Color.accentColor : Color.secondary.opacity(0.5))
            }
            .buttonStyle(.plain)

            Image(systemName: device.symbolName)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .frame(width: 15)

            Text(device.name)
                .font(.system(size: 12.5))
                .lineLimit(1)
                .frame(maxWidth: 130, alignment: .leading)

            Spacer(minLength: 6)

            if let volume = systemAudio.deviceVolumes[device.uid] {
                Button {
                    systemAudio.toggleMute(for: device)
                } label: {
                    Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(isMuted ? Color.red : Color.secondary)
                        .frame(width: 16)
                }
                .buttonStyle(.plain)
                .disabled(systemAudio.deviceMutes[device.uid] == nil)

                FlatSlider(value: Binding(get: { volume }, set: { systemAudio.setVolume($0, for: device) }), range: 0...1)
                    .disabled(isMuted)
                    .opacity(isMuted ? 0.35 : 1)

                Text("\(Int((volume * 100).rounded()))%")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 32, alignment: .trailing)
            } else {
                Text("Volume is set on the device")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        .background(isHovering ? Color.white.opacity(0.05) : .clear)
        .onHover { isHovering = $0 }
    }
}

private struct AppRow: View {
    let process: AudioProcess
    let devices: [OutputDevice]

    @EnvironmentObject var routing: RoutingManager
    @State private var isHovering = false

    private var preference: AppPreference { routing.preference(for: process.id) }
    private var isRouted: Bool { preference.deviceUID != nil }
    private var isMuted: Bool { preference.gain <= 0 }
    private var volumeBinding: Binding<Float> {
        Binding(get: { preference.gain }, set: { routing.setVolume($0, for: process.id) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(nsImage: AppIcons.icon(for: process.bundleURL))
                    .resizable()
                    .frame(width: 24, height: 24)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                Text(process.name)
                    .font(.system(size: 13))
                    .lineLimit(1)

                Spacer(minLength: 8)

                deviceMenu
            }

            HStack(spacing: 8) {
                Button {
                    routing.toggleMute(for: process.id)
                } label: {
                    Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(isMuted ? Color.red : Color.secondary)
                        .frame(width: 16)
                }
                .buttonStyle(.plain)
                .disabled(!isRouted)

                FlatSlider(value: volumeBinding)
                    .disabled(!isRouted)

                Text("\(Int((preference.gain * 100).rounded()))%")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .frame(width: 34, alignment: .trailing)

                LevelMeter { [routing, id = process.id] in routing.level(for: id) }
                    .frame(width: 7, height: 14)
            }
            .opacity(isRouted ? 1 : 0.35)

            if let notice {
                Text(notice)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(isHovering ? Color.white.opacity(0.06) : .clear)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 6)
        .onHover { isHovering = $0 }
    }

    private var notice: String? {
        switch routing.states[process.id] {
        case .deviceMissing(let name):
            let name = name ?? String(localized: "The chosen device")
            return String(localized: "\(name) isn't connected. Playing on the system default until it's back.")
        case .needsPermission:
            return String(localized: "Waiting for permission to record system audio.")
        case .failed(let message):
            return String(localized: "Couldn't route \(process.name). \(message)")
        case .active, nil:
            return nil
        }
    }

    private var deviceMenu: some View {
        DevicePicker(
            devices: devices,
            missingDevice: preference.deviceUID.flatMap { uid in
                devices.contains { $0.uid == uid } ? nil : (uid, preference.deviceName)
            },
            selectedUID: Binding(
                get: { preference.deviceUID },
                set: { uid in
                    guard uid != preference.deviceUID else { return }
                    routing.setDevice(devices.first { $0.uid == uid }, for: process.id)
                }
            )
        )
    }
}

/// Plain, native macOS pop-up button (`NSPopUpButton` under the hood) — no custom
/// drawing at all, so it renders exactly like every other dropdown in the system.
private struct DevicePicker: View {
    let devices: [OutputDevice]
    let missingDevice: (uid: String, name: String?)?
    @Binding var selectedUID: String?

    var body: some View {
        Picker("", selection: $selectedUID) {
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
        .fixedSize()
    }
}

private struct SystemVolumeRow: View {
    let symbolName: String
    let label: LocalizedStringKey
    @Binding var value: Float

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbolName)
                .font(.system(size: 12))
                .frame(width: 15)
                .foregroundStyle(.secondary)

            Text(label)
                .font(.system(size: 12.5))
                .lineLimit(1)
                .frame(maxWidth: 130, alignment: .leading)

            Spacer(minLength: 6)

            FlatSlider(value: $value, range: 0...1)

            Text("\(Int(value * 100))%")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 32, alignment: .trailing)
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
