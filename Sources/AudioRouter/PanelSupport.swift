import AppKit
import SwiftUI

extension EnvironmentValues {
    @Entry var isPanelVisible = false
}

/// Reports when the menu bar panel is actually on screen. SwiftUI keeps the panel's views
/// alive after it closes, and `onAppear`/`onDisappear` aren't a dependable substitute.
struct WindowVisibilityReader: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView(onChange: onChange) }
    func updateNSView(_ view: ReaderView, context: Context) { view.onChange = onChange }

    final class ReaderView: NSView {
        var onChange: @MainActor (Bool) -> Void
        private var isVisible = false
        private var observer: NotificationObserver?

        init(onChange: @escaping @MainActor (Bool) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used from a nib") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            #if !SCREENSHOT_MODE
            window?.isOpaque = false
            window?.backgroundColor = .clear
            #endif
            observer = window.map { window in
                NotificationObserver(center: .default, names: [NSWindow.didChangeOcclusionStateNotification], object: window) { [weak self] in
                    self?.update()
                }
            }
            update()
        }

        private func update() {
            let visible = window?.occlusionState.contains(.visible) ?? false
            guard visible != isVisible else { return }
            isVisible = visible
            // Changing SwiftUI state while the view is being installed isn't allowed.
            Task { @MainActor [weak self] in
                guard let self, self.isVisible == visible else { return }
                onChange(visible)
            }
        }
    }
}

@MainActor
enum AppIcons {
    private static var cache: [URL: NSImage] = [:]

    static func icon(for bundleURL: URL?) -> NSImage {
        guard let bundleURL else { return NSWorkspace.shared.icon(for: .unixExecutable) }
        if let cached = cache[bundleURL] { return cached }
        let icon = NSWorkspace.shared.icon(forFile: bundleURL.path)
        cache[bundleURL] = icon
        return icon
    }
}

@MainActor
enum SystemSettings {
    /// "Screen & System Audio Recording", which is where the audio-only permission lives.
    static func openAudioCapturePrivacy() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    static func openAccessibilityPrivacy() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    static func openHelp() {
        NSWorkspace.shared.open(URL(string: String(localized: "https://audiorouter-app.vercel.app/help/", comment: "Address of the help page in this language"))!)
    }
}

/// Explains the permission before macOS asks for it, or how to turn it on after a "no".
struct PermissionBanner: View {
    let status: AudioCapturePermission.Status
    let request: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Allow system audio recording")
                .font(.system(size: 12.5, weight: .semibold))
            Text(explanation)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if status == .denied {
                Button("Open Privacy Settings…", action: SystemSettings.openAudioCapturePrivacy)
            } else {
                Button("Continue…", action: request)
            }
        }
        .controlSize(.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var explanation: LocalizedStringKey {
        status == .denied
            ? "It's turned off, so apps keep playing on their usual output. Turn on AudioRouter under “System Audio Recording Only”."
            : "macOS asks for this because moving an app's sound to another device means reading it first. Audio is never saved or sent anywhere."
    }
}
