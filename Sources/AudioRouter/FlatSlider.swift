import SwiftUI

/// Drag or tap anywhere on the track. The thumb appears during interaction.
/// Works with the arrow keys and, for VoiceOver, behaves as a regular slider.
struct FlatSlider: View {
    @Binding var value: Float
    let label: Text
    var range: ClosedRange<Float> = 0...2
    var tint: Color = .accentColor
    var horizontalScrollOnly = false

    static let step: Float = 0.05
    private let trackHeight: CGFloat = 4
    private let knobWidth: CGFloat = 17
    private let knobHeight: CGFloat = 12
    @State private var hovering = false
    @GestureState private var dragging = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if SCREENSHOT_MODE
    @Environment(\.snapshotHover) private var snapshotHover
    #endif

    private var showsKnob: Bool {
        #if SCREENSHOT_MODE
        if snapshotHover { return true }
        #endif
        return isEnabled && (hovering || dragging || isFocused)
    }

    @FocusState private var isFocused: Bool
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        GeometryReader { geo in
            let usableWidth = max(geo.size.width, 1)
            let fraction = min(max((value - range.lowerBound) / (range.upperBound - range.lowerBound), 0), 1)
            let fillWidth = CGFloat(fraction) * usableWidth
            let knobX = max(0, min(fillWidth - knobWidth / 2, usableWidth - knobWidth))

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.14))
                    .frame(height: trackHeight)
                Capsule()
                    .fill((value > 1 ? Color.orange : tint).gradient)
                    .frame(width: fillWidth, height: trackHeight)

                if range.upperBound > 1 && (showsKnob || value > 1) {
                    // Where 100% is: past it, the app is being boosted.
                    Capsule()
                        .fill(Color.primary.opacity(0.23))
                        .frame(width: 1, height: 8)
                        .offset(x: CGFloat((1 - range.lowerBound) / (range.upperBound - range.lowerBound)) * usableWidth - 0.5)
                }

                Capsule()
                    .fill(Color.white)
                    .frame(width: knobWidth, height: knobHeight)
                    .shadow(color: .black.opacity(0.4), radius: 1.5, y: 0.5)
                    .overlay {
                        if isFocused { Capsule().inset(by: -3).stroke(Color.accentColor, lineWidth: 2) }
                    }
                    .opacity(showsKnob ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: showsKnob)
                    .offset(x: knobX)
            }
            .frame(height: 22)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($dragging) { _, state, _ in state = true }
                    .onChanged { drag in
                        value = Self.value(at: drag.location.x / usableWidth, in: range)
                    }
            )
        }
        .frame(height: 22)
        .overlay {
            if isEnabled {
                WheelTarget(horizontalOnly: horizontalScrollOnly) { delta, precise in
                    let next = Self.scrolled(value, delta: delta, precise: precise, in: range)
                    if next != value { value = next }
                }
                .frame(height: 22)
                .accessibilityHidden(true)
            }
        }
        // .activate: reachable with Tab when the user has keyboard navigation turned on.
        .focusable(isEnabled, interactions: .activate)
        .focused($isFocused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            switch direction {
            case .left, .down: value = Self.stepped(value, by: -1, in: range)
            case .right, .up: value = Self.stepped(value, by: 1, in: range)
            @unknown default: break
            }
        }
        .accessibilityRepresentation {
            Slider(value: $value, in: range, step: Self.step) { label }
                .accessibilityValue(Text(verbatim: "\(Int((value * 100).rounded()))%"))
        }
    }

    static func scrolled(_ value: Float, delta: CGFloat, precise: Bool, in range: ClosedRange<Float>) -> Float {
        let change = Float(delta) * (precise ? 0.0025 : 0.025)
        let next = min(range.upperBound, max(range.lowerBound, value + change))
        // Unity releases the tap. Snap on approach, but let even a tiny step leave unity.
        let approachingFromBelow = value < 1 && next > value && next >= 1 - 0.00001
        let approachingFromAbove = value > 1 && next < value && next <= 1 + 0.00001
        if range.contains(1), approachingFromBelow || approachingFromAbove {
            return 1
        }
        return next
    }

    /// Sticks to exactly 100%, which means "leave the app's volume alone".
    static func value(at fraction: CGFloat, in range: ClosedRange<Float>) -> Float {
        let value = range.lowerBound + Float(min(max(fraction, 0), 1)) * (range.upperBound - range.lowerBound)
        return abs(value - 1) < 0.02 ? 1 : value
    }

    /// The next multiple of the step, so 63% goes to 65% and not 68%.
    static func stepped(_ value: Float, by direction: Float, in range: ClosedRange<Float>) -> Float {
        let steps = value / step
        let nearest = steps.rounded()
        let isOnStep = abs(steps - nearest) < 0.01
        let next = isOnStep ? nearest + direction : (direction > 0 ? steps.rounded(.up) : steps.rounded(.down))
        return min(max((next / (1 / step)), range.lowerBound), range.upperBound)
    }
}

/// Keep the dominant axis for the gesture so drift while scrolling the list cannot unmute an app.
struct SliderScroll {
    private var horizontal: Bool?

    mutating func delta(x: CGFloat, y: CGFloat, inverted: Bool, phase: NSEvent.Phase,
                        horizontalOnly: Bool) -> CGFloat? {
        if phase.isEmpty || phase.contains(.began) || phase.contains(.mayBegin) { horizontal = nil }
        guard x != 0 || y != 0 else { return nil }
        if horizontal == nil { horizontal = abs(x) > abs(y) }
        let sign: CGFloat = inverted ? -1 : 1
        if horizontal == true { return -x * sign }
        return horizontalOnly ? nil : y * sign
    }
}

/// Only participate in wheel hit testing. Clicks and drags belong to SwiftUI.
private struct WheelTarget: NSViewRepresentable {
    let horizontalOnly: Bool
    let adjust: (CGFloat, Bool) -> Void

    func makeNSView(context: Context) -> WheelView { WheelView() }
    func updateNSView(_ view: WheelView, context: Context) {
        view.horizontalOnly = horizontalOnly
        view.adjust = adjust
    }

    final class WheelView: NSView {
        var horizontalOnly = false
        private var scroll = SliderScroll()
        var adjust: ((CGFloat, Bool) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            NSApp.currentEvent?.type == .scrollWheel ? super.hitTest(point) : nil
        }

        override func scrollWheel(with event: NSEvent) {
            // Inertia from scrolling the list must never change a volume.
            guard event.momentumPhase.isEmpty,
                  let delta = scroll.delta(x: event.scrollingDeltaX, y: event.scrollingDeltaY,
                                           inverted: event.isDirectionInvertedFromDevice, phase: event.phase,
                                           horizontalOnly: horizontalOnly) else {
                super.scrollWheel(with: event)
                return
            }
            adjust?(delta, event.hasPreciseScrollingDeltas)
        }
    }
}

#if SCREENSHOT_MODE
extension EnvironmentValues {
    @Entry var snapshotHover = false
    @Entry var snapshotHoveredApp: String? = nil
}
#endif
