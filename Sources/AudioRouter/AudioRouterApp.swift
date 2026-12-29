import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let services = AppServices()
    let updater = UpdaterController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessRouter.destroyLeakedAggregates()
        services.microphone.announceWarning = { message in
            NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
                .announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue
            ])
        }
        services.start()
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
            MenuBarIcon(microphone: appDelegate.services.microphone)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarIcon: View {
    @ObservedObject var microphone: MicrophoneController

    var body: some View {
        if let warning = microphone.muteWarning {
            Label(warning, systemImage: "exclamationmark.triangle.fill")
        } else if microphone.muted == true {
            Label("Microphone muted", systemImage: "mic.slash.fill")
        } else {
            Label("AudioRouter", systemImage: "hifispeaker.fill")
        }
    }
}
