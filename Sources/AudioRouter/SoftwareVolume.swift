import CoreAudio
import Foundation

/// The volume AudioRouter gives an output that has none of its own, like most HDMI and DisplayPort
/// monitors and many USB DACs. It's applied to the sound of each app on its way to the device.
///
/// Monitors can also be asked to change their own volume, over DDC/CI. It isn't used: on Apple
/// Silicon it takes a private API, many monitors, adapters and docks ignore it, and DACs don't
/// have it at all.
struct SoftwareVolume: Codable, Equatable {
    /// Where the slider is, from 0 to 1.
    var volume: Float = 1
    var isMuted = false

    init(volume: Float = 1, isMuted: Bool = false) {
        // Steps of 5% don't add up to exactly 1, and only at 1 is the sound left alone.
        self.volume = volume.isFinite && volume < 0.9999 ? max(0, volume) : 1
        self.isMuted = isMuted
    }

    /// What the samples are multiplied by. The square follows the ear better than the slider's own
    /// value, which would do almost nothing until the last bit: 50% is -12 dB, and 10% is -40.
    var gain: Float { isMuted ? 0 : volume * volume }

    /// Nothing worth remembering, and nothing to do to the sound.
    var isDefault: Bool { volume == 1 && !isMuted }

    /// The next of the 16 steps of the volume keys, or of 64 with Option and Shift, like macOS.
    static func stepped(_ volume: Float, up: Bool, fine: Bool = false) -> Float {
        let count: Float = fine ? 64 : 16
        let steps = volume * count, nearest = steps.rounded()
        let isOnStep = abs(steps - nearest) < 0.01
        let next = isOnStep ? nearest + (up ? 1 : -1) : steps.rounded(up ? .up : .down)
        return min(1, max(0, next / count))
    }
}

extension SoftwareVolume {
    /// Every field is optional on disk, so adding one never discards what was saved before.
    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(volume: try values.decodeIfPresent(Float.self, forKey: .volume) ?? 1,
                  isMuted: try values.decodeIfPresent(Bool.self, forKey: .isMuted) ?? false)
    }
}

extension OutputDevice {
    /// Routes play through an aggregate device of their own, and those can't contain another one.
    var canHaveSoftwareVolume: Bool {
        transportType != kAudioDeviceTransportTypeAggregate && transportType != kAudioDeviceTransportTypeAutoAggregate
    }
}
