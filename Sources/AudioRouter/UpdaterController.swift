import AppKit
import Sparkle

/// Thin wrapper around Sparkle's standard updater so SwiftUI can trigger a manual
/// check without reaching into AppKit directly. Automatic background checks and the
/// permission prompt are handled by Sparkle itself using SUFeedURL/SUPublicEDKey
/// from Info.plist.
@MainActor
final class UpdaterController: NSObject, ObservableObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: self,
        userDriverDelegate: self
    )

    private let attention = UpdateAttention(
        // NSApp.activate() is only a request on macOS 14 and later, and a menu bar app's is often
        // turned down. Sparkle uses this older call for the same reason.
        activate: { NSApp.activate(ignoringOtherApps: true) },
        raiseWindows: {
            let windows = UpdateAttention.windows(in: NSApp.windows, from: Bundle(for: SPUUpdater.self), modal: NSApp.modalWindow)
            for window in windows {
                window.orderFrontRegardless()
                window.makeKey()
            }
        })

    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var availableVersion: String?
    private(set) var isRelaunching = false

    override init() {
        super.init()
        attention.$pendingVersion.assign(to: &$availableVersion)
        controller.updater.publisher(for: \.canCheckForUpdates)
            .assign(to: &$canCheckForUpdates)
    }

    /// Starts a check, or brings forward the update window that is already open or waiting.
    func checkForUpdates() {
        attention.present { controller.checkForUpdates(nil) }
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        isRelaunching = true
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: any Error) {
        isRelaunching = false
    }

    // MARK: Gentle reminders, https://sparkle-project.org/documentation/gentle-reminders

    var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Only critical updates, so that an ordinary automatic check can't take the focus from whatever
    /// the user is doing.
    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        update.isCriticalUpdate
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        attention.updateFound(version: update.displayVersionString,
                              userInitiated: state.userInitiated, sparkleShowsIt: handleShowingUpdate)
    }

    func standardUserDriverWillShowModalAlert() {
        attention.bringForward()
    }

    func standardUserDriverWillFinishUpdateSession() {
        attention.sessionFinished()
    }
}
