import Foundation

/// The equalizer of one app, as the user left it.
struct EqualizerSettings: Codable, Equatable {
    /// Centre of each band in Hz: the ISO octaves.
    static let frequencies: [Double] = [31.25, 62.5, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    /// How far a band goes, in dB.
    static let range: ClosedRange<Float> = -12...12
    static let flat = [Float](repeating: 0, count: frequencies.count)

    /// Off keeps the bands, to compare with one click.
    var isEnabled = false
    /// One gain in dB per band, always within range.
    private(set) var gains = flat

    var isFlat: Bool { gains == Self.flat }
    /// Whether it changes the sound at all.
    var isActive: Bool { isEnabled && !isFlat }
    /// What has to be heard right now.
    var activeGains: [Float] { isEnabled ? gains : Self.flat }
    /// On or off is the same thing while every band is at 0 dB.
    func matches(_ other: EqualizerSettings) -> Bool { gains == other.gains && (isFlat || isEnabled == other.isEnabled) }
    /// Read from the bands, so moving one away from a preset and back finds it again.
    var preset: EqualizerPreset? { EqualizerPreset.allCases.first { $0.gains == gains } }

    init(isEnabled: Bool = false, gains: [Float] = flat) {
        self.isEnabled = isEnabled
        self.gains = Self.valid(gains)
    }

    init(_ preset: EqualizerPreset) { self.init(isEnabled: true, gains: preset.gains) }

    /// Someone moving a band wants to hear it, so it also turns the equalizer on.
    mutating func setGain(_ gain: Float, band: Int) {
        guard gains.indices.contains(band) else { return }
        gains[band] = Self.valid(gain)
        isEnabled = true
    }

    /// Saved gains that make no sense must not reach the filters, and JSON can't hold a NaN.
    static func valid(_ gains: [Float]) -> [Float] {
        gains.count == frequencies.count ? gains.map(valid) : flat
    }

    private static func valid(_ gain: Float) -> Float {
        gain.isFinite ? min(range.upperBound, max(range.lowerBound, gain)) : 0
    }
}

extension EqualizerSettings {
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(isEnabled: try values.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false,
                  gains: try values.decodeIfPresent([Float].self, forKey: .gains) ?? Self.flat)
    }
}

enum EqualizerPreset: CaseIterable {
    case flat, voice, bass, treble, cinema, night

    /// Bands next to each other add up, so these are gentler than they sound.
    var gains: [Float] {
        switch self {
        case .flat: EqualizerSettings.flat
        // Less rumble and boom, more of what makes words clear.
        case .voice: [-8, -5, -2, -1, 0, 2, 3.5, 3, 0.5, -1]
        case .bass: [5, 4.5, 3, 1, 0, 0, 0, 0, 0, 0]
        case .treble: [0, 0, 0, -0.5, -0.5, 0, 1, 2.5, 3.5, 4]
        // Weight for the effects and presence for the dialogue.
        case .cinema: [4, 3.5, 1.5, 0, -1, 0.5, 2, 2, 1.5, 2]
        // Nothing that goes through walls, and voices that don't need more volume.
        case .night: [-9, -7, -4, -1, 0.5, 2, 2, 1, -1.5, -3]
        }
    }

    var name: String {
        switch self {
        case .flat: String(localized: "Flat", comment: "Equalizer preset: no changes")
        case .voice: String(localized: "Voice & Podcast", comment: "Equalizer preset")
        case .bass: String(localized: "Bass Boost", comment: "Equalizer preset")
        case .treble: String(localized: "Treble Clarity", comment: "Equalizer preset")
        case .cinema: String(localized: "Cinema", comment: "Equalizer preset")
        case .night: String(localized: "Late Night", comment: "Equalizer preset")
        }
    }
}
