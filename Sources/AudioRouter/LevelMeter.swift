import AppKit
import SwiftUI

/// Segmented peak meter. Only shows real data: it follows the live peak while the app
/// goes through our own tap and sits empty otherwise.
///
/// Updates layers directly instead of redrawing SwiftUI views. Doing this 20 times per second
/// in SwiftUI made the whole panel lay out again each time.
struct LevelMeter: NSViewRepresentable {
    typealias Sample = (peak: Float, callbacks: UInt32)
    let level: @MainActor () -> Sample?
    @Environment(\.isPanelVisible) private var isPanelVisible

    func makeNSView(context: Context) -> MeterView { MeterView() }

    func updateNSView(_ view: MeterView, context: Context) {
        view.level = level
        view.isRunning = isPanelVisible
    }

    static func dismantleNSView(_ view: MeterView, coordinator: ()) { view.isRunning = false }

    // Four dB per segment, from -56 dBFS to full scale. Keep the logarithm on the UI thread.
    static let segments = 14
    static func litCount(_ peak: Float) -> Int {
        guard peak.isFinite, peak > 0 else { return 0 }
        let db = 20 * log10(min(peak, 1))
        return max(0, segments + Int(ceil(db / 4)))
    }

    @MainActor struct Envelope {
        private var lastCallback: UInt32?
        private(set) var count = 0

        mutating func update(_ sample: Sample?) {
            guard let sample else {
                lastCallback = nil
                count = 0
                return
            }
            // The last buffer can stay in memory indefinitely when the device stops asking for audio.
            let fresh = lastCallback != nil && lastCallback != sample.callbacks
            lastCallback = sample.callbacks
            count = max(fresh ? LevelMeter.litCount(sample.peak) : 0, count - 1)
        }
    }

    final class MeterView: NSView {
        var level: @MainActor () -> Sample? = { nil }
        private let leds = (0..<LevelMeter.segments).map { _ in CALayer() }
        private var timer: Timer?
        private var envelope = Envelope()

        var isRunning = false {
            didSet {
                guard isRunning != oldValue else { return }
                timer?.invalidate()
                timer = nil
                guard isRunning else { return update(nil) }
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

        private func tick() { update(level()) }

        private func update(_ sample: Sample?) {
            let previous = envelope.count
            envelope.update(sample)
            guard previous != envelope.count else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for index in min(previous, envelope.count)..<max(previous, envelope.count) {
                leds[index].opacity = index < envelope.count ? 1 : 0
            }
            CATransaction.commit()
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
                    let color: NSColor = index == leds.count - 1 ? .systemRed : index >= 11 ? .systemYellow : .systemGreen
                    led.backgroundColor = color.cgColor
                    led.opacity = index < envelope.count ? 1 : 0
                    led.cornerRadius = 0.4
                    led.frame = CGRect(x: 0, y: CGFloat(index) * pitch, width: bounds.width, height: max(0, pitch - 1))
                }
            }
            CATransaction.commit()
        }
    }
}
