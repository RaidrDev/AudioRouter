import SwiftUI

/// Opens the equalizer of an app. Blue while it changes how the app sounds.
struct EqualizerButton: View {
    let app: AppEntry

    @EnvironmentObject private var routing: RoutingManager
    @State private var presented = false
    @State private var hovering = false

    var body: some View {
        let equalizer = routing.preference(for: app.id).equalizer
        Button { presented.toggle() } label: {
            Image(systemName: "slider.vertical.3")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(equalizer.isActive ? Color.accentColor : Color.primary.opacity(0.6))
                .frame(width: 25, height: 25)
                .background(background(isActive: equalizer.isActive), in: Circle())
                .frame(height: 29)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Equalizer for \(app.name)")
        .accessibilityLabel("Equalizer for \(app.name)")
        .accessibilityValue(Text(verbatim: equalizer.isActive ? equalizer.title : String(localized: "Off")))
        .popover(isPresented: $presented, arrowEdge: .trailing) {
            EqualizerEditor(appName: app.name, equalizer: Binding(
                get: { routing.preference(for: app.id).equalizer },
                set: { routing.setEqualizer($0, for: app.id) }))
            #if SCREENSHOT_MODE
            .background(ScreenshotBackground())
            #endif
        }
    }

    private func background(isActive: Bool) -> Color {
        if hovering || presented { return Color.primary.opacity(0.09) }
        return isActive ? Color.accentColor.opacity(0.14) : .clear
    }
}

private extension EqualizerSettings {
    var title: String { preset?.name ?? String(localized: "Custom", comment: "Equalizer bands that match no preset") }
}

private struct EqualizerEditor: View {
    let appName: String
    @Binding var equalizer: EqualizerSettings
    /// A flat equalizer isn't worth saving, so here is where it stays on until a band moves.
    @State private var isOnWhileFlat = false

    private var isOn: Bool { equalizer.isEnabled || equalizer.isFlat && isOnWhileFlat }

    private static let bandWidth: CGFloat = 30
    private static let trackHeight: CGFloat = 116

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach(EqualizerPreset.allCases, id: \.self) { preset in button(for: preset) }
            }

            HStack(spacing: 0) {
                scale
                ForEach(EqualizerSettings.frequencies.indices, id: \.self) { index in band(index) }
            }
            .opacity(isOn ? 1 : 0.5)

            footer
        }
        .padding(14)
        .fixedSize(horizontal: true, vertical: true)
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Equalizer").font(.headline)
                Text(verbatim: "\(appName) · \(equalizer.title)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            Toggle("Equalizer", isOn: Binding(get: { isOn }, set: { on in turn(on) }))
                #if SCREENSHOT_MODE
                .toggleStyle(ScreenshotSwitchStyle())
                #else
                .toggleStyle(.switch)
                #endif
                .labelsHidden()
                .controlSize(.small)
                .help("Turn it off to hear the app as it is. The bands are kept.")
        }
    }

    private var footer: some View {
        HStack {
            Text("Moving a band turns the equalizer on.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .opacity(isOn ? 0 : 1)
                .accessibilityHidden(isOn)
            Spacer(minLength: 0)
            Button("Reset") {
                isOnWhileFlat = false
                equalizer = EqualizerSettings()
            }
                .controlSize(.small)
                .disabled(equalizer.isFlat && !isOn)
                .help("Put every band back at 0 dB and turn the equalizer off")
        }
    }

    private func turn(_ on: Bool) {
        isOnWhileFlat = on
        equalizer.isEnabled = on
    }

    private func button(for preset: EqualizerPreset) -> some View {
        let isSelected = isOn && equalizer.preset == preset
        return Button {
            isOnWhileFlat = true
            equalizer = EqualizerSettings(preset)
        } label: {
            Text(preset.name)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .background(isSelected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var scale: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(verbatim: "dB").frame(height: 13)
            VStack(alignment: .trailing) {
                Text(verbatim: BandSlider.text(EqualizerSettings.range.upperBound))
                Spacer()
                Text(verbatim: "0")
                Spacer()
                Text(verbatim: BandSlider.text(EqualizerSettings.range.lowerBound))
            }
            .frame(height: Self.trackHeight)
            Text(verbatim: "Hz").frame(height: 13)
        }
        .font(.system(size: 9.5))
        .monospacedDigit()
        .foregroundStyle(.secondary)
        .frame(width: 22, alignment: .trailing)
        .padding(.trailing, 4)
        .accessibilityHidden(true)
    }

    private func band(_ band: Int) -> some View {
        let gain: Float = equalizer.gains[band]
        let binding = Binding<Float>(get: { equalizer.gains[band] }, set: { new in
            isOnWhileFlat = true
            equalizer.setGain(new, band: band)
        })
        return VStack(spacing: 4) {
            Text(verbatim: BandSlider.text(gain))
                .foregroundStyle(gain == 0 ? Color.secondary : Color.primary)
                .frame(height: 13)
                .accessibilityHidden(true)
            BandSlider(gain: binding, name: Self.spokenName(band))
                .frame(height: Self.trackHeight)
            Text(verbatim: Self.shortName(band))
                .foregroundStyle(.secondary)
                .frame(height: 13)
                .accessibilityHidden(true)
        }
        .font(.system(size: 9.5, weight: .medium))
        .monospacedDigit()
        .lineLimit(1)
        .frame(width: Self.bandWidth)
    }

    /// 31, 62… as everyone writes them, although the bands are exact octaves.
    private static func shortName(_ band: Int) -> String {
        let frequency = Int(EqualizerSettings.frequencies[band])
        return frequency < 1000 ? "\(frequency)" : "\(frequency / 1000)k"
    }

    private static func spokenName(_ band: Int) -> String {
        let frequency = Int(EqualizerSettings.frequencies[band])
        return frequency < 1000 ? "\(frequency) Hz" : "\(frequency / 1000) kHz"
    }
}

/// The gain of one band, up or down from the middle. Drag, scroll or use the arrow keys.
struct BandSlider: View {
    @Binding var gain: Float
    let name: String

    static let step: Float = 0.5
    private static let range = EqualizerSettings.range
    private static let knob = CGSize(width: 16, height: 11)
    @FocusState private var isFocused: Bool
    /// Where the current drag took the knob. Kept with its start in case the end of the last one never came.
    @State private var grab: Grab?

    private struct Grab {
        let start: CGPoint
        let offset: CGFloat
    }

    // In small pieces and with closures spelled out: the compiler in Xcode 26 can crash, without any
    // error, when a method goes straight into `Binding(get:set:)` in Swift 6.
    var body: some View {
        GeometryReader { geo in
            track(height: geo.size.height)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in move(drag, height: geo.size.height) }
                        .onEnded { _ in grab = nil }
                )
        }
        .overlay {
            BandWheel { delta in set(gain + delta) }.accessibilityHidden(true)
        }
        .focusable(interactions: .activate)
        .focused($isFocused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            switch direction {
            case .up: set(gain + Self.step)
            case .down: set(gain - Self.step)
            default: break
            }
        }
        .help(Text(verbatim: "\(name): \(Self.text(gain)) dB"))
        .accessibilityRepresentation { spokenSlider }
    }

    private func track(height: CGFloat) -> some View {
        let y: CGFloat = Self.knobCenter(for: gain, height: height)
        let middle: CGFloat = height / 2
        return ZStack(alignment: .top) {
            Capsule().fill(Color.primary.opacity(0.14)).frame(width: 4)
            Rectangle().fill(Color.primary.opacity(0.23)).frame(width: 10, height: 1).offset(y: middle - 0.5)
            Capsule().fill(Color.accentColor.gradient)
                .frame(width: 4, height: abs(y - middle))
                .offset(y: min(y, middle))
            knobView.offset(y: y - Self.knob.height / 2)
        }
    }

    private var knobView: some View {
        Capsule().fill(Color.white)
            .frame(width: Self.knob.width, height: Self.knob.height)
            .shadow(color: .black.opacity(0.4), radius: 1.5, y: 0.5)
            .overlay {
                if isFocused { Capsule().inset(by: -3).stroke(Color.accentColor, lineWidth: 2) }
            }
    }

    private var spokenSlider: some View {
        let value = Binding<Float>(get: { gain }, set: { new in set(new) })
        return Slider(value: value, in: Self.range, step: Self.step) { Text(verbatim: name) }
            .accessibilityValue(Text(verbatim: "\(Self.text(gain)) dB"))
    }

    private func move(_ drag: DragGesture.Value, height: CGFloat) {
        let offset: CGFloat
        if let grab, grab.start == drag.startLocation {
            offset = grab.offset
        } else {
            offset = Self.grabOffset(at: drag.startLocation.y, gain: gain, height: height)
            grab = Grab(start: drag.startLocation, offset: offset)
        }
        set(Self.gain(at: drag.location.y - offset, height: height))
    }

    private func set(_ new: Float) {
        let new = Self.rounded(new)
        if new != gain { gain = new }
    }

    /// The knob stays inside the track, so its centre covers a bit less.
    private static func travel(_ height: CGFloat) -> CGFloat { max(1, height - knob.height) }

    static func knobCenter(for gain: Float, height: CGFloat) -> CGFloat {
        travel(height) * CGFloat((range.upperBound - gain) / (range.upperBound - range.lowerBound)) + knob.height / 2
    }

    /// How far from its centre the knob was taken, so that it doesn't jump to the pointer.
    /// Anywhere else on the track it does go there.
    static func grabOffset(at y: CGFloat, gain: Float, height: CGFloat) -> CGFloat {
        let offset = y - knobCenter(for: gain, height: height)
        return abs(offset) <= knob.height / 2 ? offset : 0
    }

    static func gain(at y: CGFloat, height: CGFloat) -> Float { gain(at: (y - knob.height / 2) / travel(height)) }

    /// From 0 at the top to 1 at the bottom.
    static func gain(at fraction: CGFloat) -> Float {
        rounded(range.upperBound - Float(min(max(fraction, 0), 1)) * (range.upperBound - range.lowerBound))
    }

    static func rounded(_ gain: Float) -> Float {
        min(range.upperBound, max(range.lowerBound, (gain / step).rounded() * step))
    }

    static func text(_ gain: Float) -> String {
        let style = FloatingPointFormatStyle<Double>.number
            .precision(.fractionLength(0...1))
            .sign(strategy: .always(includingZero: false))
        return Double(gain).formatted(style)
    }
}

/// Steps of a band from the scroll wheel or the trackpad.
private struct BandWheel: NSViewRepresentable {
    let adjust: (Float) -> Void

    func makeNSView(context: Context) -> WheelView { WheelView() }
    func updateNSView(_ view: WheelView, context: Context) { view.adjust = adjust }

    final class WheelView: NSView {
        var adjust: ((Float) -> Void)?
        private var scroll = SliderScroll()
        private var steps = ScrollSteps()

        override func hitTest(_ point: NSPoint) -> NSView? {
            NSApp.currentEvent?.type == .scrollWheel ? super.hitTest(point) : nil
        }

        override func scrollWheel(with event: NSEvent) {
            guard event.momentumPhase.isEmpty,
                  let delta = scroll.delta(x: event.scrollingDeltaX, y: event.scrollingDeltaY,
                                           inverted: event.isDirectionInvertedFromDevice, phase: event.phase, horizontalOnly: false) else { return }
            if event.phase.contains(.began) { steps = ScrollSteps() }
            let count = steps.add(delta, precise: event.hasPreciseScrollingDeltas)
            if count != 0 { adjust?(Float(count) * BandSlider.step) }
        }
    }
}

/// A trackpad sends many movements smaller than a step. They count once they add up to one.
struct ScrollSteps {
    private var rest: CGFloat = 0

    mutating func add(_ delta: CGFloat, precise: Bool) -> Int {
        guard precise else { return delta > 0 ? 1 : delta < 0 ? -1 : 0 }
        rest += delta / 5
        let steps = rest.rounded(.towardZero)
        rest -= steps
        return Int(steps)
    }
}
