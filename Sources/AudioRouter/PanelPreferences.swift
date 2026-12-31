import SwiftUI

enum PanelTheme: String, CaseIterable {
    case system, light, dark

    var scheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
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
        guard precise else { return delta > 0 ? 1 : -1 }
        if remainder * delta < 0 { remainder = 0 }
        remainder += delta
        guard abs(remainder) >= 20 else { return 0 }
        remainder.formTruncatingRemainder(dividingBy: 20)
        return delta > 0 ? 1 : -1
    }
}
