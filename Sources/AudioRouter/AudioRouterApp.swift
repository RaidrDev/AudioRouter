import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var wheelMonitor: Any?
    private var scroll = MenuVolumeScroll()
    let services = AppServices()
    let updater = UpdaterController()
    private let volumeHUD = VolumeHUD()

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessRouter.destroyLeakedAggregates()
        services.microphone.announceWarning = { message in
            NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
                .announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue
            ])
        }
        services.volumeKeys.showFeedback = { [volumeHUD] in volumeHUD.show($0, volume: $1, isMuted: $2) }
        services.start()
        wheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, let content = event.window?.contentView else { return event }
            var hit = content.hitTest(event.locationInWindow)
            while let view = hit {
                if view is NSStatusBarButton {
                    let steps = scroll.steps(x: event.scrollingDeltaX, y: event.scrollingDeltaY,
                                             inverted: event.isDirectionInvertedFromDevice,
                                             precise: event.hasPreciseScrollingDeltas,
                                             phase: event.phase, momentum: event.momentumPhase)
                    services.systemAudio.adjustDefaultVolume(steps: steps)
                    return nil
                }
                hit = view.superview
            }
            return event
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let microphone = services.microphone
        let reply = QuitPolicy.reply(to: NSAppleEventManager.shared().currentAppleEvent,
                                     relaunching: updater.isRelaunching,
                                     hasMuteChanges: microphone.hasMuteChanges)
        guard reply == .terminateLater else { return reply }
        // AppKit runs a modal loop while waiting for our reply. The main
        // dispatch queue may still be inside the call to terminate().
        RunLoop.main.perform(inModes: [.modalPanel, .default]) { [self] in
            MainActor.assumeIsolated {
                microphone.whenMuteSettles { self.confirmQuit() }
            }
        }
        return .terminateLater
    }

    private func confirmQuit() {
        let microphone = services.microphone
        let devices = microphone.mutedByAudioRouter()
        guard !devices.isEmpty else { NSApp.reply(toApplicationShouldTerminate: true); return }
        let prompt = NSAlert()
        prompt.messageText = String(localized: "Unmute before quitting?")
        let names = devices.map(\.name).joined(separator: ", ")
        prompt.informativeText = String(localized: "AudioRouter muted \(names). If you quit muted, the microphone may still be muted in your next call.")
        prompt.addButton(withTitle: String(localized: "Quit Muted"))
        prompt.addButton(withTitle: String(localized: "Unmute and Quit"))
        guard prompt.runModal() == .alertSecondButtonReturn else {
            NSApp.reply(toApplicationShouldTerminate: true)
            return
        }
        microphone.unmuteForQuit(devices) { success in
            if !success {
                let error = NSAlert()
                error.messageText = String(localized: "Couldn't confirm that the microphone is unmuted. Check your input before quitting.")
                error.runModal()
            }
            NSApp.reply(toApplicationShouldTerminate: success)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let wheelMonitor { NSEvent.removeMonitor(wheelMonitor) }
        services.routing.shutDown()
    }
}

@main
struct AudioRouterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var launchAtLogin = LaunchAtLoginController()

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(services: appDelegate.services)
                .environmentObject(appDelegate.updater)
                .environmentObject(launchAtLogin)
        } label: {
            MenuBarIcon(microphone: appDelegate.services.microphone, updater: appDelegate.updater)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarIcon: View {
    @AppStorage("menuIcon") private var icon = MenuIcon.hifi
    @ObservedObject var microphone: MicrophoneController
    @ObservedObject var updater: UpdaterController

    var body: some View {
        if let warning = microphone.muteWarning {
            Label(warning, systemImage: "exclamationmark.triangle.fill")
        } else if microphone.muted == true {
            Label("Microphone muted", systemImage: "mic.slash.fill")
        } else if updater.availableVersion != nil {
            Image(nsImage: .updateBadge(icon))
                .accessibilityLabel("AudioRouter, update available")
        } else {
            Label("AudioRouter", systemImage: icon.rawValue)
        }
    }
}

private extension NSImage {
    /// The usual icon with a dot in its corner. A template, so the menu bar still tints it.
    static func updateBadge(_ icon: MenuIcon) -> NSImage {
        let symbol = NSImage(systemSymbolName: icon.rawValue, accessibilityDescription: nil)!
        let size = NSSize(width: symbol.size.width + 4, height: symbol.size.height + 2)
        let image = NSImage(size: size, flipped: false) { _ in
            symbol.draw(in: NSRect(origin: .zero, size: symbol.size))
            let dot = NSRect(x: size.width - 7, y: size.height - 7, width: 7, height: 7)
            // Clear a ring around the dot so it doesn't merge with the symbol.
            NSGraphicsContext.current?.compositingOperation = .clear
            NSBezierPath(ovalIn: dot.insetBy(dx: -1.5, dy: -1.5)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            NSBezierPath(ovalIn: dot).fill()
            return true
        }
        image.isTemplate = true
        return image
    }
}
