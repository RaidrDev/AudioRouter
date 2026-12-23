import AppKit
import SwiftUI

/// Classic single-bar VU meter. Only shows real data: it follows the live peak while the app
/// goes through our own tap and sits empty otherwise.
///
/// Moves a layer directly instead of redrawing SwiftUI views. Doing this 20 times per second
/// in SwiftUI made the whole panel lay out again each time.
struct LevelMeter: NSViewRepresentable {
    let level: @MainActor () -> Float
    @Environment(\.isPanelVisible) private var isPanelVisible

    func makeNSView(context: Context) -> MeterView { MeterView() }

    func updateNSView(_ view: MeterView, context: Context) {
        view.level = level
        view.isRunning = isPanelVisible
    }

    static func dismantleNSView(_ view: MeterView, coordinator: ()) { view.isRunning = false }

    final class MeterView: NSView {
        var level: @MainActor () -> Float = { 0 }
        private let bar = CALayer()
        private var timer: Timer?
        private var fraction: CGFloat = 0

        var isRunning = false {
            didSet {
                guard isRunning != oldValue else { return }
                timer?.invalidate()
                timer = nil
                guard isRunning else { return show(0) }
                let timer = Timer(timeInterval: 1.0 / 20.0, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.tick() }
                }
                // .common keeps it moving while a slider is being dragged.
                RunLoop.main.add(timer, forMode: .common)
                self.timer = timer
            }
        }

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = true
            layer?.addSublayer(bar)
            setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used from a nib") }

        private func tick() {
            // sqrt boosts quiet moments instead of only reacting to loud peaks — reads as
            // a much livelier, more sensitive meter.
            let level = level()
            let target = level > 0.001 ? min(sqrt(CGFloat(level)) * 1.5, 1) : 0
            // Up at once, down gradually.
            let next = max(target, fraction - 0.12)
            if next != fraction { show(next) }
        }

        private func show(_ value: CGFloat) {
            fraction = value
            draw()
        }

        override func layout() {
            super.layout()
            draw()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            draw()
        }

        private func draw() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.12).cgColor
                bar.backgroundColor = (fraction > 0.85 ? NSColor.systemRed : NSColor.controlAccentColor).cgColor
            }
            layer?.cornerRadius = bounds.width / 2
            bar.frame = CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height * fraction)
            CATransaction.commit()
        }
    }
}
