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
    func panelSurface(_ scheme: ColorScheme) -> some View {
        let shape = RoundedRectangle(cornerRadius: 19, style: .continuous)
        return background(.white.opacity(scheme == .dark ? 0.075 : 0.55), in: shape)
        .background {
            if #available(macOS 26.0, *) {
                Color.clear.glassEffect(.regular, in: shape)
            } else {
                shape.fill(.ultraThinMaterial)
            }
        }
        .overlay {
            shape.strokeBorder(.white.opacity(0.24).gradient, lineWidth: 0.75)
                .allowsHitTesting(false)
        }
    }
}
