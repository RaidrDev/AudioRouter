import SwiftUI

/// Shows the volume for a moment after a volume key, since macOS doesn't for these devices.
@MainActor
final class VolumeHUD {
    private static let visibleTime: TimeInterval = 1.4
    private static let size = NSSize(width: 250, height: 62)

    private let scheduler: any Scheduling
    private var panel: NSPanel?
    private var hiding: ScheduledAction?

    init(scheduler: any Scheduling = SystemScheduler()) { self.scheduler = scheduler }

    func show(_ device: OutputDevice, volume: Float, isMuted: Bool) {
        let panel = panel ?? Self.makePanel()
        self.panel = panel
        let content = VolumeHUDView(name: device.name, symbolName: device.symbolName, volume: volume, isMuted: isMuted)
        if let view = panel.contentView as? NSHostingView<VolumeHUDView> {
            view.rootView = content
        } else {
            panel.contentView = NSHostingView(rootView: content)
            panel.setContentSize(Self.size)
        }
        if let screen = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: screen.maxX - Self.size.width - 12, y: screen.maxY - Self.size.height - 12))
        }
        panel.animator().alphaValue = 1
        panel.orderFrontRegardless()
        hiding = scheduler.schedule(after: Self.visibleTime) { [weak self] in self?.hide() }
    }

    private func hide() {
        guard let panel else { return }
        hiding = nil
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // Another key may have brought it back in the meantime.
                if self?.hiding == nil { panel.orderOut(nil) }
            }
        }
    }

    private static func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.alphaValue = 0
        return panel
    }
}

private struct VolumeHUDView: View {
    let name: String
    let symbolName: String
    let volume: Float
    let isMuted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: symbolName).foregroundStyle(.secondary)
                Text(name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                Image(systemName: isMuted || volume <= 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .foregroundStyle(.secondary)
            }
            .font(.system(size: 12, weight: .medium))

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.15))
                    Capsule().fill(Color.primary.opacity(isMuted ? 0.3 : 0.85))
                        .frame(width: geometry.size.width * CGFloat(volume))
                }
            }
            .frame(height: 5)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
