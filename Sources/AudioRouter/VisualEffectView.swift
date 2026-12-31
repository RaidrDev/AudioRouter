import SwiftUI

/// Native translucent vibrancy background, matching the look of system menu extras
/// (and SoundSource's own panel) instead of SwiftUI's flat opaque default.
struct VisualEffectView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
    }
}

extension View {
    func panelSurface(dark: Bool) -> some View {
        // Tint the material, leaving the foreground and accessibility contrast untouched.
        background(dark ? Color.black.opacity(0.62) : .clear)
        .background {
            if #available(macOS 26.0, *) {
                Color.clear.glassEffect(.regular, in: RoundedRectangle(cornerRadius: 19))
            } else {
                Rectangle().fill(.ultraThinMaterial)
            }
        }
    }
}
