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

    private static let bandWidth: CGFloat = 30
    private static let trackHeight: CGFloat = 116

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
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
                Toggle("Equalizer", isOn: $equalizer.isEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                    .help("Turn it off to hear the app as it is. The bands are kept.")
            }

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                ForEach(EqualizerPreset.allCases, id: \.self, content: button)
            }

            HStack(spacing: 0) {
                scale
                ForEach(EqualizerSettings.frequencies.indices, id: \.self, content: band)
            }
            .opacity(equalizer.isEnabled ? 1 : 0.5)

            HStack {
                Text("Moving a band turns the equalizer on.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .opacity(equalizer.isEnabled ? 0 : 1)
                    .accessibilityHidden(equalizer.isEnabled)
                Spacer(minLength: 0)
                Button("Reset") { equalizer = EqualizerSettings() }
                    .controlSize(.small)
                    .disabled(equalizer == EqualizerSettings())
                    .help("Put every band back at 0 dB and turn the equalizer off")
            }
        }
        .padding(14)
        .fixedSize(horizontal: true, vertical: true)
    }

    private func button(for preset: EqualizerPreset) -> some View {
        let isSelected = equalizer.isEnabled && equalizer.preset == preset
        return Button { equalizer = EqualizerSettings(preset) } label: {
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
        let gain = equalizer.gains[band]
        return VStack(spacing: 4) {
            Text(verbatim: BandSlider.text(gain))
                .foregroundStyle(gain == 0 ? Color.secondary : Color.primary)
                .frame(height: 13)
                .accessibilityHidden(true)
            BandSlider(gain: Binding(get: { equalizer.gains[band] }, set: { equalizer.setGain($0, band: band) }),
                       name: Self.spokenName(band))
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

    var body: some View {
        GeometryReader { geo in
            // The knob stays inside the track, so its centre covers a bit less.
            let travel = max(1, geo.size.height - Self.knob.height)
            let y = travel * CGFloat((Self.range.upperBound - gain) / (Self.range.upperBound - Self.range.lowerBound)) + Self.knob.height / 2
            let middle = geo.size.height / 2

            ZStack(alignment: .top) {
                Capsule().fill(Color.primary.opacity(0.14)).frame(width: 4)
                Rectangle().fill(Color.primary.opacity(0.23)).frame(width: 10, height: 1).offset(y: middle - 0.5)
                Capsule().fill(Color.accentColor.gradient)
                    .frame(width: 4, height: abs(y - middle))
                    .offset(y: min(y, middle))
                Capsule().fill(Color.white)
                    .frame(width: Self.knob.width, height: Self.knob.height)
                    .shadow(color: .black.opacity(0.4), radius: 1.5, y: 0.5)
                    .overlay {
                        if isFocused { Capsule().inset(by: -3).stroke(Color.accentColor, lineWidth: 2) }
                    }
                    .offset(y: y - Self.knob.height / 2)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                set(Self.gain(at: (drag.location.y - Self.knob.height / 2) / travel))
            })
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
        .accessibilityRepresentation {
            Slider(value: Binding(get: { gain }, set: set), in: Self.range, step: 1) { Text(verbatim: name) }
                .accessibilityValue(Text(verbatim: "\(Self.text(gain)) dB"))
        }
    }

    private func set(_ new: Float) {
        let new = Self.rounded(new)
        if new != gain { gain = new }
    }

    /// From 0 at the top to 1 at the bottom.
    static func gain(at fraction: CGFloat) -> Float {
        rounded(range.upperBound - Float(min(max(fraction, 0), 1)) * (range.upperBound - range.lowerBound))
    }

    static func rounded(_ gain: Float) -> Float {
        min(range.upperBound, max(range.lowerBound, (gain / step).rounded() * step))
    }

    static func text(_ gain: Float) -> String {
        Double(gain).formatted(.number.precision(.fractionLength(0...1)).sign(strategy: .always(includingZero: false)))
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
