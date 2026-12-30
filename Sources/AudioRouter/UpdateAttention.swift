import AppKit

/// What AudioRouter does around Sparkle's windows, kept apart from Sparkle so it can be tested.
///
/// AudioRouter has no Dock icon (LSUIElement), so a window it shows can end up behind other apps.
/// Checks the user asks for bring Sparkle forward. Updates Sparkle finds by itself leave a
/// reminder in the menu bar and the panel until the user deals with them, and only the ones it
/// shows anyway, the critical ones, bring their window forward too.
@MainActor
final class UpdateAttention: ObservableObject {
    /// The version waiting for the user, if Sparkle found one on its own.
    @Published private(set) var pendingVersion: String?

    typealias Action = @MainActor () -> Void

    private let activate: Action
    private let raiseWindows: Action
    private let later: @MainActor (@escaping Action) -> Void

    init(activate: @escaping Action,
         raiseWindows: @escaping Action,
         later: @escaping @MainActor (@escaping Action) -> Void = { UpdateAttention.onNextTurn($0) }) {
        self.activate = activate
        self.raiseWindows = raiseWindows
        self.later = later
    }

    /// For anything the user clicked. `show` asks Sparkle for a new check or for its open window.
    func present(_ show: () -> Void) {
        activate()
        show()
        bringForward()
    }

    /// Sparkle's window may not be on screen yet, and the menu or panel that was clicked is still
    /// closing, so this waits for the next turn of the run loop.
    func bringForward() {
        later { [activate, raiseWindows] in
            activate()
            raiseWindows()
        }
    }

    /// Sparkle doesn't activate the app for a window it opens by itself long after launch, so one
    /// it shows has to be brought forward as well.
    func updateFound(version: String, userInitiated: Bool, sparkleShowsIt: Bool) {
        if !userInitiated { pendingVersion = version }
        if userInitiated || sparkleShowsIt { bringForward() }
    }

    /// Installed, skipped, postponed or failed: there is nothing left to remind about.
    func sessionFinished() {
        pendingVersion = nil
    }

    /// Also runs while a modal alert, such as "You're up to date", is open.
    static func onNextTurn(_ action: @escaping Action) {
        RunLoop.main.perform(inModes: [.default, .modalPanel]) {
            MainActor.assumeIsolated(action)
        }
    }

    /// The windows on screen that belong to the code in `bundle`, plus the modal alert if any.
    static func windows<Window: UpdateWindow>(in windows: [Window], from bundle: Bundle, modal: Window?) -> [Window] {
        windows.filter { window in
            guard window.isVisible else { return false }
            if window === modal { return true }
            guard let owner = window.owner else { return false }
            return Bundle(for: type(of: owner)) == bundle
        }
    }
}

/// What the filter needs from a window. A protocol because xctest can't create real ones.
@MainActor
protocol UpdateWindow: AnyObject {
    var isVisible: Bool { get }
    var owner: AnyObject? { get }
}

extension NSWindow: UpdateWindow {
    var owner: AnyObject? { windowController }
}
