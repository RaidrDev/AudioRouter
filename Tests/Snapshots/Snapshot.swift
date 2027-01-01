import AppKit
import CoreAudio
import SwiftUI

/// Renders the real panel with sample apps and devices, for the website, the README and for
/// reviewing the interface. Only Core Audio and the updater are replaced.
/// Usage: Snapshot <output folder> <suffix>
@main
struct Snapshot {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let folder = URL(fileURLWithPath: CommandLine.arguments[1]), suffix = CommandLine.arguments[2]
        for scenario in Scenario.all {
            for (theme, name) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let appearance = NSAppearance(named: name)!
                NSApp.appearance = appearance
                let image = render(scenario, appearance: appearance)
                if theme == "light", !scenario.name.hasPrefix("popover"), !scenario.name.hasPrefix("settings") {
                    let height = folder.appending(path: "apps-\(scenario.name)-\(suffix).txt")
                    try! String(Int((appsHeight + 10) * 3)).write(to: height, atomically: true, encoding: .utf8)
                }
                let file = folder.appending(path: "panel-\(scenario.name)-\(theme)-\(suffix).png")
                try! image.representation(using: .png, properties: [:])!.write(to: file)
            }
        }
        let text = accessibilityTrees.sorted { $0.key < $1.key }.map { "## \($0.key)\n\($0.value.joined(separator: "\n"))\n" }.joined(separator: "\n")
        try! text.write(to: folder.appending(path: "accessibility-\(suffix).txt"), atomically: true, encoding: .utf8)
        exit(0)
    }

    @MainActor static var appsHeight: CGFloat = 0
    @MainActor static var accessibilityTrees: [String: [String]] = [:]

    /// What VoiceOver finds in the panel, in order.
    @MainActor static func accessibilityTree(of view: NSView) -> [String] {
        // SwiftUI only builds its accessibility tree when something asks for it like this.
        NSApp.accessibilitySetValue(true, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        var lines: [String] = []
        // SwiftUI's elements answer the accessibility methods without declaring the protocol.
        func ask(_ element: NSObject, _ name: String) -> Any? {
            element.responds(to: Selector((name))) ? element.value(forKey: name) : nil
        }
        func visit(_ element: NSObject, depth: Int) {
            guard depth < 40 else { return }
            let role = ask(element, "accessibilityRole") as? String ?? ""
            let text = ["accessibilityLabel", "accessibilityTitle", "accessibilityValue", "accessibilityValueDescription", "accessibilityHelp"]
                .compactMap { ask(element, $0) }.map { "\($0)" }.filter { !$0.isEmpty }
            let isShown = !role.isEmpty && role != "AXUnknown" && !(role == "AXGroup" && text.isEmpty)
            if isShown { lines.append(String(repeating: "  ", count: depth) + role + " " + text.joined(separator: " | ")) }
            for child in ask(element, "accessibilityChildren") as? [NSObject] ?? [] { visit(child, depth: isShown ? depth + 1 : depth) }
        }
        visit(view, depth: 0)
        return lines
    }

    @MainActor static func render(_ scenario: Scenario, appearance: NSAppearance) -> NSBitmapImageRep {
        let services = scenario.makeServices()
        services.start()
        services.panelVisibilityChanged(true)
        let preferences = MemoryDefaults()
        if scenario.name == "compact" { preferences.set("compact", forKey: "panelSize") }
        let view = NSHostingView(rootView: MenuContentView(services: services, isPanelVisible: true)
            .defaultAppStorage(preferences)
            .environment(\.snapshotHoveredApp, scenario.name == "hover" ? "com.apple.Music" : nil)
            .environmentObject(scenario.makeUpdater())
            .environmentObject(LaunchAtLoginController()))
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 460, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        window.contentView = view
        window.setContentSize(view.fittingSize)
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        window.setContentSize(view.fittingSize)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        if scenario.name.hasPrefix("microphone") {
            press(String(localized: "Microphone"), in: view)
            window.setContentSize(view.fittingSize)
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        }
        if scenario.name == "edit" {
            _ = accessibilityTree(of: view)
            press(String(localized: "Edit volume for \(Scenario.speakers.name)"), in: view)
            precondition(accessibilityTree(of: view).contains { $0.contains("AXTextField") })
        }
        let target: NSView
        if scenario.name.hasPrefix("settings") {
            press(String(localized: "Settings"), in: view)
            let settings = NSApp.windows.compactMap { $0 as? SettingsWindow }.first!
            precondition(settings.isVisible)
            target = settings.contentView!.superview!
            if scenario.name.hasPrefix("settings-keys") {
                press(String(localized: "Microphone & Shortcuts"), in: target)
                precondition(accessibilityTree(of: target).contains { $0.contains(String(localized: "Control Monitors and DACs")) })
            }
        } else if scenario.name.hasPrefix("popover") {
            let name = services.processStore.processes.first { $0.id == "com.apple.Music" }!.name
            let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
            let isEqualizer = scenario.name.hasPrefix("popover-equalizer")
            press(isEqualizer ? String(localized: "Equalizer for \(name)") : String(localized: "Output for \(name)"), in: view)
            guard let popover = NSApp.windows.first(where: { $0.isVisible && !existing.contains(ObjectIdentifier($0)) }),
                  let content = popover.contentView else { preconditionFailure("Popover did not open") }
            precondition(content.bounds.height < 450, "Popover should fit on screen")
            target = content
        } else {
            target = view
        }
        if appearance.name == .darkAqua {
            let tree = accessibilityTree(of: target)
            if scenario.name == "profiles-missing" {
                precondition(tree.contains { $0.contains("AXStaticText") && $0.contains(Scenario.headphones.name)
                    && $0.contains(scenario.profiles.profiles[0].name) }, "VoiceOver should read the inline profile warning")
            }
            accessibilityTrees[scenario.name] = tree
        }
        let scale = 3.0
        let image = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(target.bounds.width * scale), pixelsHigh: Int(target.bounds.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        image.size = target.bounds.size
        target.cacheDisplay(in: target.bounds, to: image)
        if appearance.name == .darkAqua && (scenario.name == "main" || scenario.name == "settings") {
            checkSystemTheme(target)
        }
        if scenario.name == "edit" {
            checkVolumeEditing(view, services)
        }
        if scenario.name == "software" {
            checkSoftwareVolume(view, services.systemAudio)
        }
        if scenario.name == "microphone", appearance.name == .darkAqua {
            checkMicrophoneUpdates(view, services.microphone)
            press(String(localized: "Output"), in: view)
            precondition(accessibilityTree(of: view).contains { $0.contains(String(localized: "Sound Effects")) })
        }
        if scenario.name == "profiles", appearance.name == .darkAqua {
            checkProfiles(target, services.profiles)
        }
        if let settings = target.window as? SettingsWindow {
            if appearance.name == .darkAqua {
                let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .capsLock],
                    timestamp: 0, windowNumber: settings.windowNumber, context: nil, characters: "W",
                    charactersIgnoringModifiers: "W", isARepeat: false, keyCode: 13)!
                precondition(settings.performKeyEquivalent(with: key))
            } else {
                settings.standardWindowButton(.closeButton)!.performClick(nil)
            }
            precondition(!settings.isVisible)
        }
        window.close()
        return image
    }

    @MainActor static func checkSystemTheme(_ target: NSView) {
        func find(_ view: NSView) -> WindowTheme.ThemeView? {
            if let theme = view as? WindowTheme.ThemeView { return theme }
            for child in view.subviews {
                if let theme = find(child) { return theme }
            }
            return nil
        }
        let theme = find(target)!
        let window = target.window!
        theme.theme = .light
        precondition(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua)
        theme.theme = .system
        precondition(window.appearance == nil)
        precondition(window.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua)
    }

    @MainActor static func checkVolumeEditing(_ view: NSView, _ services: AppServices) {
        let window = view.window!
        func replaceSelection(_ value: String) -> NSTextView {
            let editor = window.firstResponder as! NSTextView
            precondition(editor.selectedRange() == NSRange(location: 0, length: editor.string.utf16.count))
            editor.insertText(value, replacementRange: editor.selectedRange())
            return editor
        }
        let device = Scenario.speakers
        let label = String(localized: "Edit volume for \(device.name)")
        replaceSelection("95").doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        precondition(services.systemAudio.deviceVolumes[device.uid] == 0.5)
        press(label, in: view)
        _ = replaceSelection("90")
        services.systemAudio.setVolume(0.8, for: device)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        precondition(!accessibilityTree(of: view).contains { $0.contains("AXTextField") })
        precondition(services.systemAudio.deviceVolumes[device.uid] == 0.8)
        press(label, in: view)
        replaceSelection("75%").doCommand(by: #selector(NSResponder.insertNewline(_:)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        precondition(services.systemAudio.deviceVolumes[device.uid] == 0.75)
        let app = services.processStore.processes.first { $0.id == "com.apple.Music" }!
        press(String(localized: "Edit volume for \(app.name)"), in: view)
        _ = replaceSelection("150")
        window.makeFirstResponder(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        precondition(services.routing.preference(for: app.id).gain == 1.5)
    }

    /// A monitor without volume of its own behaves like any other row.
    @MainActor static func checkSoftwareVolume(_ view: NSView, _ audio: SystemAudioController) {
        let device = Scenario.monitor
        let edit = String(localized: "Edit volume for \(device.name)")
        _ = accessibilityTree(of: view)
        press(edit, in: view)
        let editor = view.window!.firstResponder as! NSTextView
        precondition(editor.string == "60")
        editor.insertText("30", replacementRange: editor.selectedRange())
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        precondition(audio.outputs.softwareVolumes[device.uid] == SoftwareVolume(volume: 0.3))
        press(String(localized: "Mute \(device.name)"), in: view)
        precondition(audio.outputs.softwareVolumes[device.uid] == SoftwareVolume(volume: 0.3, isMuted: true))
        press(edit, in: view)
        precondition(!accessibilityTree(of: view).contains { $0.contains("AXTextField") }, "muted outputs can't be edited")
        press(String(localized: "Unmute \(device.name)"), in: view)
        precondition(audio.outputs.softwareVolumes[device.uid] == SoftwareVolume(volume: 0.3))
    }

    /// Presses the real buttons: one applies a profile, the other opens the field for a new one.
    @MainActor static func checkProfiles(_ view: NSView, _ profiles: ProfileController) {
        let other = profiles.profiles[1]
        press(other.name, in: view)
        precondition(profiles.active?.id == other.id)
        press(String(localized: "Save Current…"), in: view)
        precondition(accessibilityTree(of: view).contains { $0.contains("AXTextField") })
        press(String(localized: "Cancel"), in: view)
        precondition(!accessibilityTree(of: view).contains { $0.contains("AXTextField") })
    }

    @MainActor static func press(_ label: String, in view: NSView) {
        func find(_ element: NSObject, depth: Int) -> NSObject? {
            if element.responds(to: Selector(("accessibilityLabel"))), element.value(forKey: "accessibilityLabel") as? String == label,
               element.value(forKey: "accessibilityRole") as? String == "AXButton" { return element }
            guard depth < 40, element.responds(to: Selector(("accessibilityChildren"))) else { return nil }
            for child in element.value(forKey: "accessibilityChildren") as? [NSObject] ?? [] {
                if let found = find(child, depth: depth + 1) { return found }
            }
            return nil
        }
        guard let button = find(view, depth: 0) else { preconditionFailure("no button called \(label)") }
        button.perform(Selector(("accessibilityPerformPress")))
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    }

    /// Keep the same view mounted throughout. Separate snapshots miss a row
    /// that only reads the controller when SwiftUI first creates it.
    @MainActor static func checkMicrophoneUpdates(_ view: NSView, _ microphone: MicrophoneController) {
        let name = microphone.current!.name
        let before = accessibilityTree(of: view)
        precondition(before.contains { $0.contains(String(localized: "Mute \(name)")) })
        precondition(before.contains { $0.contains(String(localized: "Locked")) })
        microphone.toggleMute()
        let muted = accessibilityTree(of: view)
        precondition(muted.contains { $0.contains(String(localized: "Unmute \(name)")) })
        microphone.lock(to: nil)
        let unlocked = accessibilityTree(of: view)
        precondition(unlocked.contains { $0.contains(String(localized: "Lock to…")) })
    }
}

/// Close to what the translucent panel looks like over a plain desktop.
struct ScreenshotBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        colorScheme == .dark ? Color(red: 0.14, green: 0.14, blue: 0.16) : Color(red: 0.95, green: 0.95, blue: 0.96)
    }
}

/// Offscreen AppKit windows draw native switches in gray even when they are on.
/// Keep the native control and show its active appearance when taking screenshots.
struct ScreenshotSwitchStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration)
            .toggleStyle(.switch)
            .overlay {
                if configuration.isOn {
                    Capsule()
                        .fill(Color.accentColor)
                        .overlay(alignment: .trailing) {
                            Capsule()
                                .fill(.white)
                                .frame(width: 26, height: 16)
                                .padding(.trailing, 2)
                        }
                        .frame(width: 42, height: 20)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }
}

@MainActor final class UpdaterController: ObservableObject {
    @Published var canCheckForUpdates = true
    var availableVersion: String?
    func checkForUpdates() {}
}

@MainActor
struct Scenario {
    var name: String
    var permission = AudioCapturePermission.Status.authorized
    var devices: [OutputDevice] = [speakers, headphones, monitor]
    var apps: [(bundleID: String, playing: Bool)] = [("com.apple.Music", true), ("com.apple.Safari", true)]
    var preferences: [String: AppPreference] = [
        "com.apple.Music": AppPreference(deviceUID: "headphones", deviceName: "AirPods Pro", volume: 0.65),
    ]

    var failsToRoute = false
    var fallback = FallbackOutput.systemDefault
    var availableVersion: String?
    var profiles = ProfileLibrary()
    var defaultUID = "speakers"
    var softwareVolumes: [String: SoftwareVolume] = [:]

    func makeUpdater() -> UpdaterController {
        let updater = UpdaterController()
        updater.availableVersion = availableVersion
        return updater
    }

    static var all: [Scenario] {
        [
            Scenario(name: "main"),
            Scenario(name: "edit"),
            Scenario(name: "compact"),
            Scenario(name: "microphone"),
            Scenario(name: "microphone-missing"),
            Scenario(name: "hover"),
            Scenario(name: "popover"),
            Scenario(name: "popover-many", devices: [speakers, headphones, monitor] + (1...15).map {
                OutputDevice(objectID: AudioObjectID(10 + $0), uid: "usb-\($0)", name: "USB \($0)",
                             transportType: kAudioDeviceTransportTypeUSB)
            }),
            Scenario(name: "equalizer", preferences: equalized(EqualizerSettings(.voice))),
            Scenario(name: "popover-equalizer", preferences: equalized(EqualizerSettings(.bass))),
            Scenario(name: "popover-equalizer-custom", preferences: equalized(EqualizerSettings(isEnabled: true, gains: [-12, -4.5, 0, 3, 12, 6, -2, 0, 1.5, 4]))),
            Scenario(name: "popover-equalizer-off", preferences: [:]),
            Scenario(name: "settings"),
            Scenario(name: "settings-keys"),
            Scenario(name: "settings-keys-denied"),
            Scenario(name: "software", devices: [speakers, monitor, dac], preferences: ["com.apple.Music": AppPreference(volume: 0.65)],
                     defaultUID: "monitor", softwareVolumes: ["monitor": SoftwareVolume(volume: 0.6), "dac": SoftwareVolume(volume: 0.4, isMuted: true)]),
            Scenario(name: "update", availableVersion: "0.4.1"),
            Scenario(name: "profiles", profiles: library(using: headphones)),
            Scenario(name: "profiles-missing", devices: [speakers, monitor], profiles: library(using: headphones)),
            Scenario(name: "permission", permission: .notDetermined, preferences: [:]),
            Scenario(name: "denied", permission: .denied),
            Scenario(name: "missing", devices: [speakers, monitor]),
            Scenario(name: "volume", apps: [("com.apple.Music", true), ("com.apple.Safari", true), ("com.apple.FaceTime", true)], preferences: [
                "com.apple.Music": AppPreference(deviceUID: "headphones", deviceName: "AirPods Pro", volume: 0.4),
                "com.apple.Safari": AppPreference(volume: 1.3),
                "com.apple.FaceTime": AppPreference(deviceUID: "speakers", deviceName: speakers.name, isMuted: true),
            ]),
            Scenario(name: "prepared", apps: [("com.apple.Music", true)], preferences: [
                "com.apple.Music": AppPreference(deviceUID: "headphones", deviceName: "AirPods Pro", volume: 0.65),
                "com.apple.podcasts": AppPreference(deviceUID: "headphones", deviceName: "AirPods Pro", appName: "Podcasts", volume: 0.8),
                "com.apple.TV": AppPreference(deviceUID: "monitor", deviceName: "LG HDR 4K", appName: "TV", volume: 1),
            ]),
            Scenario(name: "missing-boosted", devices: [speakers, monitor], preferences: boosted),
            Scenario(name: "missing-boosted-monitor", devices: [speakers, monitor], preferences: boosted, fallback: .device(uid: "monitor", name: "LG HDR 4K")),
            Scenario(name: "missing-silent", devices: [speakers, monitor], preferences: boosted, fallback: .silence),
            Scenario(name: "empty", apps: [], preferences: [:]),
            Scenario(name: "ahead", apps: [("com.apple.Music", true)], preferences: [
                "com.apple.Music": AppPreference(volume: 0.4),
                "com.apple.Safari": AppPreference(deviceUID: "monitor", deviceName: "LG HDR 4K", appName: "Safari", volume: 0.8),
                "com.apple.podcasts": AppPreference(deviceUID: "gone", deviceName: isSpanish ? "Auriculares de la oficina con un nombre largo" : "Office headphones with a long name", appName: "Podcasts"),
            ]),
            Scenario(name: "many", apps: [("com.apple.Music", true)], preferences: Dictionary(uniqueKeysWithValues: (1...8).map {
                ("app\($0)", AppPreference(appName: "App \($0)", isPinned: true))
            })),
            Scenario(name: "failed", preferences: ["com.apple.Music": AppPreference(deviceUID: "headphones", deviceName: "AirPods Pro")], failsToRoute: true),
        ]
    }

    static func equalized(_ equalizer: EqualizerSettings) -> [String: AppPreference] {
        ["com.apple.Music": AppPreference(deviceUID: "headphones", deviceName: "AirPods Pro", volume: 0.65, equalizer: equalizer)]
    }
    static let boosted = ["com.apple.Music": AppPreference(deviceUID: "headphones", deviceName: "AirPods Pro", volume: 1.5)]
    static func library(using device: OutputDevice) -> ProfileLibrary {
        let work = AudioProfile(name: isSpanish ? "Trabajo" : "Work", apps: [
            "com.apple.Music": AppPreference(deviceUID: device.uid, deviceName: device.name, volume: 0.65),
        ], trigger: .init(uid: device.uid, name: device.name))
        let others = (isSpanish ? ["Cine", "Reunión", "Noche"] : ["Movies", "Meeting", "Night"])
            .map { AudioProfile(name: $0) }
        return ProfileLibrary(profiles: [work] + others, lastAppliedID: work.id)
    }
    static let isSpanish = Locale.preferredLanguages.first?.hasPrefix("es") ?? false
    static let speakers = OutputDevice(objectID: 1, uid: "speakers", name: isSpanish ? "Altavoces del MacBook Pro" : "MacBook Pro Speakers", transportType: kAudioDeviceTransportTypeBuiltIn)
    static let headphones = OutputDevice(objectID: 2, uid: "headphones", name: "AirPods Pro", transportType: kAudioDeviceTransportTypeBluetooth)
    static let monitor = OutputDevice(objectID: 3, uid: "monitor", name: "LG HDR 4K", transportType: kAudioDeviceTransportTypeDisplayPort)
    static let dac = OutputDevice(objectID: 8, uid: "dac", name: "USB DAC", transportType: kAudioDeviceTransportTypeUSB)

    func makeServices() -> AppServices {
        let processes = FakeProcessSource(), devices = FakeDeviceSource(), alert = FakeAlertVolume()
        for (index, app) in apps.enumerated() {
            let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app.bundleID)
            let name = url.map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? app.bundleID
            processes.entries[AudioObjectID(100 + index)] = .init(
                pid: pid_t(100 + index),
                identity: ProcessIdentity(key: app.bundleID, name: name, bundleURL: url, kind: .app),
                playing: app.playing)
        }
        devices.list = self.devices
        devices.defaultUID = defaultUID
        devices.volumes = ["speakers": 0.5, "headphones": 0.4]
        devices.mutes = ["speakers": false, "headphones": false]
        let defaults = MemoryDefaults()
        AppPreferenceStore(defaults: defaults).save(preferences)
        AppPreferenceStore(defaults: defaults).saveFallback(fallback)
        AppPreferenceStore(defaults: defaults).saveProfiles(profiles)
        AppPreferenceStore(defaults: defaults).saveSoftwareVolumes(softwareVolumes)
        AppPreferenceStore(defaults: defaults).saveUsesVolumeKeys(name == "settings-keys-denied")
        let scheduler = ManualScheduler()
        let inputs = FakeInputSource()
        let mic = InputDevice(objectID: 4, uid: "builtin", name: Self.isSpanish ? "Micrófono del MacBook Pro" : "MacBook Pro Microphone")
        inputs.list = [mic, InputDevice(objectID: 6, uid: "pods", name: "AirPods Pro"),
                       InputDevice(objectID: 7, uid: "studio", name: "Studio USB")]
        inputs.currentID = mic.objectID
        inputs.mutes[mic.uid] = name == "volume"
        let microphone = MicrophoneController(source: inputs, scheduler: scheduler, store: AppPreferenceStore(defaults: defaults))
        if name == "main" || name == "microphone" { microphone.lock(to: mic) }
        if name == "missing" || name == "microphone-missing" { microphone.lock(to: InputDevice(objectID: 5, uid: "usb", name: "USB Mic")) }
        let systemAudio = SystemAudioController(source: devices, alert: alert, scheduler: scheduler, store: AppPreferenceStore(defaults: defaults))
        return AppServices(
            processStore: AudioProcessStore(source: processes, scheduler: scheduler),
            systemAudio: systemAudio,
            microphone: microphone,
            routing: RoutingManager(store: AppPreferenceStore(defaults: defaults), permission: FakePermission(permission), scheduler: scheduler) { [failsToRoute] process, device, source, gain, _ in
                if failsToRoute { throw CoreAudioError.noResponse }
                let route = FakeRoute(process: process, device: device, source: source, gain: gain)
                route.level = 0.3
                return route
            },
            profileStore: AppPreferenceStore(defaults: defaults),
            scheduler: scheduler,
            volumeKeys: VolumeKeyController(systemAudio: systemAudio, store: AppPreferenceStore(defaults: defaults), scheduler: scheduler,
                                            permission: FakeAccessibility(), makeTap: { _, _ in nil }))
    }
}
