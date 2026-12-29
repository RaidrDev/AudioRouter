import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let services = AppServices()

    func applicationDidFinishLaunching(_ notification: Notification) {
        ProcessRouter.destroyLeakedAggregates()
        services.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        services.routing.shutDown()
    }
}

@main
struct AudioRouterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var updater = UpdaterController()
    @StateObject private var launchAtLogin = LaunchAtLoginController()

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(services: appDelegate.services)
                .environmentObject(updater)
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
        if microphone.muted == true {
            Label("Microphone muted", systemImage: "mic.slash.fill")
        } else {
            Label("AudioRouter", systemImage: "hifispeaker.fill")
        }
    }
}
