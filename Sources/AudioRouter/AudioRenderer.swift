import CoreAudio
import Foundation

/// A 32-bit cell that the UI thread and the audio thread can both touch without locks.
final class AtomicCell: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<UInt32>

    init(_ value: UInt32 = 0) {
        storage = .allocate(capacity: 1)
        storage.initialize(to: value)
    }

    convenience init(_ value: Float) { self.init(value.bitPattern) }

    deinit { storage.deallocate() }

    var float: Float {
        get { Float(bitPattern: ar_atomic_load_u32(storage)) }
        set { ar_atomic_store_u32(storage, newValue.bitPattern) }
    }

    var count: UInt32 { ar_atomic_load_u32(storage) }

    func increment() { ar_atomic_increment_u32(storage) }
}

/// Where the tap's audio sits in the buffer list the IOProc receives. An output device with
/// a built-in microphone contributes its own input buffers *before* the tap's.
struct TapLayout: Equatable {
    var firstBuffer: Int
    var bufferCount: Int
    var channelCount: Int
}

/// Zero-based output channels that carry left and right.
struct StereoPair: Hashable {
    var left: Int
    var right: Int

    static let standard = StereoPair(left: 0, right: 1)
}

/// Copies the tapped audio to the output device's buffers. Runs on the real-time audio
/// thread, so `render` must never allocate, lock, or call into Objective-C.
///
/// It maps channels explicitly instead of copying bytes: the tap is a stereo mix, but the
/// device may be mono (Bluetooth during a call), multichannel (HDMI), or split its channels
/// over several streams (many USB interfaces).
final class AudioRenderer: @unchecked Sendable {
    /// Target linear gain, written by the UI.
    let gain: AtomicCell
    /// Peak of the last buffer before gain, read by the level meter.
    let level = AtomicCell(Float(0))
    /// Number of callbacks so far; lets the owner notice a device that never calls back.
    let callbacks = AtomicCell(UInt32(0))

    private let layout: TapLayout
    private let stereoPair: StereoPair
    private let maxGainStep: Float
    private let limiterRelease: Float

    // Only touched by the audio thread. Starts at zero so a new route fades in.
    private var currentGain: Float = 0
    private var limiter: Float = 1

    init(layout: TapLayout, stereoPair: StereoPair, sampleRate: Double, gain: Float) {
        let rate = Float(sampleRate > 0 ? sampleRate : 48_000)
        self.layout = layout
        self.stereoPair = stereoPair
        self.gain = AtomicCell(gain)
        maxGainStep = 1 / (rate * 0.015)
        limiterRelease = 1 - exp(-1 / (rate * 0.1))
    }

    private struct Channel {
        var samples: UnsafeMutablePointer<Float>
        var stride: Int
        var frames: Int
    }

    func render(input: UnsafeMutableAudioBufferListPointer, output: UnsafeMutableAudioBufferListPointer) {
        callbacks.increment()

        var outputChannels = 0
        for buffer in output {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            outputChannels += Int(buffer.mNumberChannels)
        }

        guard outputChannels > 0,
              let sourceLeft = tapChannel(0, in: input),
              let sourceRight = tapChannel(min(1, layout.channelCount - 1), in: input)
        else {
            level.float = 0
            return
        }

        let isMono = outputChannels == 1
        let pairFits = stereoPair.left < outputChannels && stereoPair.right < outputChannels
        let pair = pairFits ? stereoPair : .standard
        let left = Self.channel(isMono ? 0 : pair.left, in: output, from: 0, count: output.count)
        let right = isMono ? nil : Self.channel(pair.right, in: output, from: 0, count: output.count)

        var frames = min(sourceLeft.frames, sourceRight.frames)
        if let left { frames = min(frames, left.frames) }
        if let right { frames = min(frames, right.frames) }

        let target = max(0, gain.float)
        var peak: Float = 0

        for frame in 0..<frames {
            var l = sourceLeft.samples[frame * sourceLeft.stride]
            var r = sourceRight.samples[frame * sourceRight.stride]
            if !l.isFinite { l = 0 }
            if !r.isFinite { r = 0 }
            let samplePeak = max(abs(l), abs(r))
            peak = max(peak, samplePeak)

            // Move towards the target gradually: a sudden jump is an audible click.
            let delta = target - currentGain
            if delta != 0 {
                currentGain = abs(delta) <= maxGainStep ? target : currentGain + (delta > 0 ? maxGainStep : -maxGainStep)
            }

            // Boosting above 100% can exceed full scale. Turn the whole signal down just
            // enough instead of letting the device clip it. Untouched at 100% or below.
            if currentGain > 1, samplePeak * currentGain * limiter > 1 {
                limiter = 1 / (samplePeak * currentGain)
            } else if limiter < 1 {
                limiter += (1 - limiter) * limiterRelease
                if limiter > 0.9999 { limiter = 1 }
            }

            let scale = currentGain * limiter
            l *= scale
            r *= scale
            if currentGain > 1 {
                // Rounding in the division above can land a hair over full scale.
                l = min(1, max(-1, l))
                r = min(1, max(-1, r))
            }

            if isMono {
                if let left { left.samples[frame * left.stride] = (l + r) * 0.5 }
            } else {
                if let left { left.samples[frame * left.stride] = l }
                if let right { right.samples[frame * right.stride] = r }
            }
        }

        level.float = peak
    }

    /// Reads only from the tap's own buffers. If the layout doesn't match what was agreed
    /// when the route was created, stay silent rather than risk playing a microphone.
    private func tapChannel(_ index: Int, in input: UnsafeMutableAudioBufferListPointer) -> Channel? {
        guard layout.firstBuffer >= 0, layout.bufferCount > 0,
              layout.firstBuffer + layout.bufferCount == input.count else { return nil }
        var channels = 0
        for i in 0..<layout.bufferCount { channels += Int(input[layout.firstBuffer + i].mNumberChannels) }
        guard channels == layout.channelCount else { return nil }
        return Self.channel(index, in: input, from: layout.firstBuffer, count: layout.bufferCount)
    }

    private static func channel(_ index: Int, in list: UnsafeMutableAudioBufferListPointer, from first: Int, count: Int) -> Channel? {
        var remaining = index
        for i in first..<(first + count) {
            let buffer = list[i]
            let channels = Int(buffer.mNumberChannels)
            if remaining < channels {
                guard let data = buffer.mData else { return nil }
                return Channel(
                    samples: data.assumingMemoryBound(to: Float.self).advanced(by: remaining),
                    stride: channels,
                    frames: Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels)
                )
            }
            remaining -= channels
        }
        return nil
    }
}
