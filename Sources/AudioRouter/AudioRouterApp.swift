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
        MenuBarExtra("AudioRouter", systemImage: "hifispeaker.fill") {
            MenuContentView(services: appDelegate.services)
                .environmentObject(updater)
                .environmentObject(launchAtLogin)
        }
        .menuBarExtraStyle(.window)
    }
}
