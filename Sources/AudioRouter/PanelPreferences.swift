import SwiftUI

enum PanelTheme: String, CaseIterable {
    case system, light, dark

    @MainActor var appearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// Clear the explicit AppKit appearance when switching back to System, even
/// if the hosting window has been open through several theme changes.
struct WindowTheme: NSViewRepresentable {
    let theme: PanelTheme

    func makeNSView(context: Context) -> ThemeView { ThemeView() }

    func updateNSView(_ view: ThemeView, context: Context) {
        view.theme = theme
    }

    final class ThemeView: NSView {
        var theme = PanelTheme.system {
            didSet { if theme != oldValue { window?.appearance = theme.appearance } }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.appearance = theme.appearance
        }
    }
}

enum MenuIcon: String, CaseIterable {
    case hifi = "hifispeaker.fill"
    case speaker = "speaker.wave.2.fill"
    case headphones
    case waveform
}

enum PanelSize: String, CaseIterable {
    case compact, comfortable

    var width: CGFloat { self == .compact ? 424 : 460 }
}

struct VolumeEdit {
    let original: Float
    var initialText: String { String(Int((original * 100).rounded())) }

    func result(_ text: String?, current: Float, maximum: Int) -> Float? {
        guard current == original, let text, text != initialText else { return nil }
        return VolumePercent.parse(text, maximum: maximum)
    }
}

enum VolumePercent {
    static func parse(_ text: String, maximum: Int) -> Float? {
        var number = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if number.last == "%" {
            number.removeLast()
            number = number.trimmingCharacters(in: .whitespaces)
        }
        guard let value = Int(number) else { return nil }
        return Float(min(maximum, max(0, value))) / 100
    }
}

struct MenuVolumeScroll {
    private var remainder: CGFloat = 0

    mutating func steps(x: CGFloat, y: CGFloat, inverted: Bool, precise: Bool,
                        phase: NSEvent.Phase, momentum: NSEvent.Phase) -> Int {
        if !phase.intersection([.began, .cancelled, .ended]).isEmpty || !precise { remainder = 0 }
        guard momentum.isEmpty, phase.intersection([.cancelled, .ended]).isEmpty,
              abs(y) > abs(x) else { return 0 }
        let delta = inverted ? -y : y
        // Limit a single accelerated event to a 20 percentage point change.
        let limit: CGFloat = 4
        if !precise {
            let ticks = Int(min(limit, max(1, abs(delta))))
            return delta > 0 ? ticks : -ticks
        }
        if remainder * delta < 0 { remainder = 0 }
        remainder += delta
        guard abs(remainder) >= 20 else { return 0 }
        let steps = Int(min(limit, max(-limit, remainder / 20)))
        remainder.formTruncatingRemainder(dividingBy: 20)
        return steps
    }
}
