import Sparkle

/// Thin wrapper around Sparkle's standard updater so SwiftUI can trigger a manual
/// check without reaching into AppKit directly. Automatic background checks and the
/// permission prompt are handled by Sparkle itself using SUFeedURL/SUPublicEDKey
/// from Info.plist.
@MainActor
final class UpdaterController: NSObject, ObservableObject, SPUUpdaterDelegate {
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: self,
        userDriverDelegate: nil
    )

    @Published private(set) var canCheckForUpdates = false
    private(set) var isRelaunching = false

    override init() {
        super.init()
        controller.updater.publisher(for: \.canCheckForUpdates)
            .assign(to: &$canCheckForUpdates)
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        isRelaunching = true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        isRelaunching = false
    }
}
