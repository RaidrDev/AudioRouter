import AppKit
import SwiftUI

/// Segmented peak meter. Only shows real data: it follows the live peak while the app
/// goes through our own tap and sits empty otherwise.
///
/// Updates layers directly instead of redrawing SwiftUI views. Doing this 20 times per second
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

    static func litCount(_ peak: Float) -> Int {
        guard peak.isFinite, peak > 0.001 else { return 0 }
        return Int(ceil(sqrt(min(peak, 1)) * 8))
    }

    final class MeterView: NSView {
        var level: @MainActor () -> Float = { 0 }
        private let leds = (0..<8).map { _ in CALayer() }
        private var timer: Timer?
        private var count = 0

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
            for led in leds { layer?.addSublayer(led) }
            setAccessibilityElement(false)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not used from a nib") }

        private func tick() {
            let next = max(LevelMeter.litCount(level()), count - 1)
            if next != count { show(next) }
        }

        private func show(_ value: Int) {
            count = value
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
                let pitch = bounds.height / CGFloat(leds.count)
                for (index, led) in leds.enumerated() {
                    let color: NSColor = index == 7 ? .systemRed : index >= 5 ? .systemYellow : .systemGreen
                    led.backgroundColor = (index < count ? color : NSColor.labelColor.withAlphaComponent(0.13)).cgColor
                    led.cornerRadius = 0.7
                    led.frame = CGRect(x: 0, y: CGFloat(index) * pitch, width: bounds.width, height: max(0, pitch - 1))
                }
            }
            CATransaction.commit()
        }
    }
}
