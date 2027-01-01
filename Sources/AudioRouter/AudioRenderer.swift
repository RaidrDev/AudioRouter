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

    func increment() { add(1) }
    func add(_ value: UInt32) { ar_atomic_add_u32(storage, value) }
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

/// How much of a tapped channel goes to the left and to the right.
struct ChannelMix: Hashable {
    var channel: Int
    var left: Float
    var right: Float

    /// For taps that macOS has already mixed.
    static func stereo(channelCount: Int) -> [ChannelMix] {
        channelCount == 1 ? [ChannelMix(channel: 0, left: 1, right: 1)]
            : [ChannelMix(channel: 0, left: 1, right: 0), ChannelMix(channel: 1, left: 0, right: 1)]
    }

    /// Mixes what an app sends to a multichannel device. Its stereo pair keeps its level, centre
    /// and surround join at −3 dB, as usual, and the subwoofer is left out. Channels with no
    /// known purpose, like the outputs of an audio interface, are taken as more stereo pairs.
    static func downmix(channelCount: Int, pair: StereoPair, labels: [AudioChannelLabel]) -> [ChannelMix] {
        let fits = pair.left < channelCount && pair.right < channelCount
        let pair = fits ? pair : .standard
        let labels = labels.count == channelCount ? labels : []
        let joined = Float(0.5).squareRoot()
        return (0..<channelCount).compactMap { channel -> ChannelMix? in
            if channel == pair.left { return ChannelMix(channel: channel, left: 1, right: 0) }
            if channel == pair.right { return ChannelMix(channel: channel, left: 0, right: 1) }
            let label = labels.isEmpty ? kAudioChannelLabel_Unknown : labels[channel]
            if subwoofers.contains(label) { return nil }
            if centres.contains(label) { return ChannelMix(channel: channel, left: joined, right: joined) }
            if lefts.contains(label) { return ChannelMix(channel: channel, left: joined, right: 0) }
            if rights.contains(label) { return ChannelMix(channel: channel, left: 0, right: joined) }
            return channel.isMultiple(of: 2) ? ChannelMix(channel: channel, left: 1, right: 0) : ChannelMix(channel: channel, left: 0, right: 1)
        }
    }

    private static let subwoofers: Set = [kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LFE2]
    private static let centres: Set = [
        kAudioChannelLabel_Center, kAudioChannelLabel_CenterSurround, kAudioChannelLabel_TopCenterSurround,
        kAudioChannelLabel_VerticalHeightCenter, kAudioChannelLabel_TopBackCenter, kAudioChannelLabel_Mono,
    ]
    private static let lefts: Set = [
        kAudioChannelLabel_Left, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_LeftCenter, kAudioChannelLabel_LeftSurroundDirect,
        kAudioChannelLabel_VerticalHeightLeft, kAudioChannelLabel_TopBackLeft, kAudioChannelLabel_RearSurroundLeft, kAudioChannelLabel_LeftWide,
    ]
    private static let rights: Set = [
        kAudioChannelLabel_Right, kAudioChannelLabel_RightSurround, kAudioChannelLabel_RightCenter, kAudioChannelLabel_RightSurroundDirect,
        kAudioChannelLabel_VerticalHeightRight, kAudioChannelLabel_TopBackRight, kAudioChannelLabel_RearSurroundRight, kAudioChannelLabel_RightWide,
    ]
}

/// Notices a tap that arrives too early for the end of every buffer. On macOS 26, after a freeze of
/// some 50 ms, each buffer has a hole of silence in it, always in the same place and for as long as
/// the route lasts. macOS resamples what the tap delivers, and in a short hole the ringing of its
/// filter leaves nothing that looks like silence. But sound isn't quiet at the same place of
/// buffer after buffer by itself: neither beats nor notes know where the buffers start.
struct HoleDetector {
    /// Bigger buffers aren't looked at, and in smaller ones a hole looks like any wave.
    static let maxFrames = 4096
    private static let minFrames = 32
    /// With fewer buffers it could be chance.
    private static let shortestWindow = 48
    /// This far below the sound around it, a sample is quiet. In 19 minutes of loops and ringtones, with
    /// buffers of 512, no place was quiet in more than 60 % of them. In a broken tap with holes too
    /// short to be plain cuts it's 77 to 100 %: some buffers arrive in time.
    static let quiet: Float = 0.1
    /// Quiet places closer than this are the same hole.
    private static let ringing = 16
    /// Holes much longer than this leave enough silence to be plain cuts.
    private static let longestHole = 72
    /// The buffer being heard: how loud each place is, and whether it's quiet.
    private let samples: UnsafeMutablePointer<Float>
    private let isQuiet: UnsafeMutablePointer<UInt16>
    private var quietFrames = 0
    /// How many buffers of this window were quiet at each place, and how loud it was in all of them.
    private let counts: UnsafeMutablePointer<UInt16>
    private let profile: UnsafeMutablePointer<Float>
    private let windowFrames: Int
    private var frames = 0
    private var buffers = 0
    private var skippedFrames = 0

    init(sampleRate: Float) {
        samples = .allocate(capacity: Self.maxFrames)
        samples.initialize(repeating: 0, count: Self.maxFrames)
        isQuiet = .allocate(capacity: Self.maxFrames)
        isQuiet.initialize(repeating: 0, count: Self.maxFrames)
        counts = .allocate(capacity: Self.maxFrames)
        counts.initialize(repeating: 0, count: Self.maxFrames)
        profile = .allocate(capacity: Self.maxFrames)
        profile.initialize(repeating: 0, count: Self.maxFrames)
        windowFrames = Int(sampleRate)
    }

    func deallocate() {
        samples.deallocate()
        isQuiet.deallocate()
        counts.deallocate()
        profile.deallocate()
    }

    mutating func add(_ sample: Float, isQuiet quiet: Bool, at frame: Int) {
        guard frame < Self.maxFrames else { return }
        samples[frame] = sample
        isQuiet[frame] = quiet ? 1 : 0
        if quiet { quietFrames += 1 }
    }

    /// Ends a buffer. When it completes a window, about once per second of sound, returns how many
    /// of its buffers had the hole.
    mutating func endBuffer(frames count: Int, isSounding: Bool, loudness: Float) -> UInt32? {
        defer { quietFrames = 0 }
        if count != frames {
            clear()
            frames = count
        }
        guard (Self.minFrames...Self.maxFrames).contains(count) else { return nil }
        // Pauses between words or notes say nothing, whatever their place. After a long one, start over.
        let mostQuiet = max(count / 2, min(count - 4, Self.longestHole))
        guard isSounding, quietFrames <= mostQuiet else {
            skippedFrames += count
            if skippedFrames >= windowFrames { clear() }
            return nil
        }
        skippedFrames = 0
        let scale = 1 / loudness
        for frame in 0..<count {
            counts[frame] += isQuiet[frame]
            profile[frame] += samples[frame] * scale
        }
        buffers += 1
        guard buffers >= Self.shortestWindow, buffers * count >= windowFrames || buffers == Int(UInt16.max) else { return nil }
        defer { clear() }
        return buffersWithHole()
    }

    private func buffersWithHole() -> UInt32 {
        // One hole, and only one: higher tones in step with the buffers are quiet in several places.
        // The ringing can split it in two, and it can go on into the next buffer.
        let limit = UInt16((buffers * 7 + 9) / 10)
        guard let last = (0..<frames).last(where: { counts[$0] >= limit }) else { return 0 }
        var holes = 0, most: UInt16 = 0, previous = last - frames, start = 0, end = 0
        var sound: Float = 0, soundFrames = 0
        for frame in 0..<frames {
            guard counts[frame] >= limit else {
                sound += profile[frame]
                soundFrames += 1
                continue
            }
            if frame - previous > Self.ringing {
                holes += 1
                (start, end) = (frame, previous + frames)
            }
            previous = frame
            most = max(most, counts[frame])
        }
        guard holes == 1, soundFrames > 0 else { return 0 }
        // Next to a hole the sound is back within three samples. A low tone in step with the buffers
        // crosses zero at the same place of each one too, but slowly: the bigger they are, the slower.
        var edge: Float = 0
        for distance in 1...min(3, frames / 16) {
            edge = max(edge, profile[(end + distance) % frames], profile[(start - distance + frames) % frames])
        }
        return edge * 2 > sound / Float(soundFrames) ? UInt32(most) : 0
    }

    private mutating func clear() {
        if buffers > 0 {
            counts.update(repeating: 0, count: frames)
            profile.update(repeating: 0, count: frames)
        }
        (buffers, skippedFrames) = (0, 0)
    }
}

/// Notices the same hole when only some buffers have it, now and then or in bursts: the tap is right at
/// the limit. Averaged over all the buffers it's lost among the music, so here each hole counts by
/// itself: a short quiet stretch where the sound stops and comes back within three samples. Music has
/// some too, but not at the same place of the buffer time after time.
struct ScatteredHoleDetector {
    /// In smaller buffers there aren't enough places to tell them apart.
    private static let frameCounts = 64...HoleDetector.maxFrames
    private static let holeLengths = 12...80
    /// How loud it has to be next to the hole, on both sides and on one of them, against the sound around it.
    private static let edge: Float = 0.15
    private static let sharpEdge: Float = 0.3
    /// This many holes at the same place are a broken tap. In 19 minutes of loops and ringtones, even
    /// playing each one over and over, 8 would do without a false alarm, and 6 wouldn't.
    static let enough = 12
    /// They have to go on for a while, or a note in step with the buffers would do.
    private static let shortestSpan = 0.5
    /// Sound to look back at, in seconds. Big buffers need more to have enough of them.
    private static let window = 5.0
    private static let shortestWindow = 400
    /// The ringing moves the ends of the hole a little.
    private static let samePlace = 3
    private static let capacity = 512

    private struct Hole {
        var time = 0
        /// Where in the buffer the sound comes back, and where it had stopped. Before the first sample,
        /// it was in the buffer before.
        var end = 0
        var start = 0
    }
    /// The last ones, the oldest being overwritten.
    private let holes: UnsafeMutablePointer<Hole>
    private var found = 0
    private let sampleRate: Double
    private var frames = 0
    /// Frames so far, up to the current buffer.
    private var time = 0

    /// The last three samples, the latest first, and the quiet stretch they lead to.
    private var recent: (Float, Float, Float) = (0, 0, 0)
    private var quietFrames = 0
    private var before: Float = 0
    /// A stretch that has just ended, while the two samples after it arrive.
    private var candidate = Hole()
    private var after: Float = 0
    private var awaited = 0

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
        holes = .allocate(capacity: Self.capacity)
        holes.initialize(repeating: Hole(), count: Self.capacity)
    }

    func deallocate() { holes.deallocate() }

    private var windowFrames: Int { max(Int(sampleRate * Self.window), Self.shortestWindow * frames) }

    /// Returns whether this sample completes the evidence.
    mutating func add(_ sample: Float, loudness: Float, isQuiet: Bool, at frame: Int) -> Bool {
        defer { recent = (sample, recent.0, recent.1) }
        var isBroken = false
        if awaited > 0 {
            after = max(after, sample)
            awaited -= 1
            if awaited == 0, loudness > AudioRenderer.audibleCut, min(before, after) >= loudness * Self.edge, max(before, after) >= loudness * Self.sharpEdge {
                isBroken = record(candidate)
            }
        }
        if isQuiet {
            if quietFrames == 0, awaited == 0 { before = max(recent.0, recent.1, recent.2) }
            quietFrames += 1
        } else {
            if awaited == 0, Self.holeLengths.contains(quietFrames) {
                candidate = Hole(time: time + frame, end: frame, start: frame - quietFrames)
                (after, awaited) = (sample, 2)
            }
            quietFrames = 0
        }
        return isBroken
    }

    mutating func endBuffer(frames count: Int) {
        if count != frames {
            frames = count
            (found, awaited) = (0, 0)
        }
        time += count
    }

    private func isSamePlace(_ one: Int, _ other: Int) -> Bool {
        let distance = abs(one - other) % frames
        return min(distance, frames - distance) <= Self.samePlace
    }

    private mutating func record(_ hole: Hole) -> Bool {
        // The size of the first buffer isn't known until it ends.
        guard Self.frameCounts.contains(frames) else { return false }
        holes[found % Self.capacity] = hole
        found += 1
        // Going back from this one, most of them have to be at its place: higher notes in step with the
        // buffers have several places, and drums any.
        let oldest = hole.time - windowFrames, span = Int(sampleRate * Self.shortestSpan)
        var same = 0, all = 0
        while all < min(found, Self.capacity) {
            let other = holes[(found - 1 - all) % Self.capacity]
            guard other.time >= oldest else { break }
            all += 1
            // One end is enough: how much arrives late can change.
            guard isSamePlace(other.end, hole.end) || isSamePlace(other.start, hole.start) else { continue }
            same += 1
            if same >= Self.enough, same * 3 >= all * 2, hole.time - other.time >= span {
                found = 0
                return true
            }
        }
        return false
    }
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
    let equalizer: AppEqualizer
    /// Peak of the last buffer before the equalizer and the gain, read by the level meter.
    let level = AtomicCell(Float(0))
    /// Number of callbacks so far; lets the owner notice a device that never calls back.
    let callbacks = AtomicCell(UInt32(0))
    /// Times an output device went on without its route, all routes together: a cut in the
    /// sound. Suspending a route counts too.
    static let skips = AtomicCell(UInt32(0))
    /// Times the app's sound stopped dead. When a tap loses its place the sound falls 40 dB in a
    /// third of a millisecond, much faster than anything fades out. If it loses only the end of
    /// every buffer, or of some, each one is a cut.
    let cuts = AtomicCell(UInt32(0))
    /// Times it has looked for a hole in every buffer: how long that takes depends on their size.
    let holeChecks = AtomicCell(UInt32(0))
    /// Times it has found holes in only some of the buffers.
    let scatteredHoles = AtomicCell(UInt32(0))
    /// How long the app has been silent, in samples.
    private let silence = AtomicCell(Float(0))
    var isSilent: Bool { silence.float >= silenceLimit }
    private let sounded = AtomicCell(UInt32(0))
    /// Buffers with something audible from the app so far.
    var soundCount: UInt32 { sounded.count }

    private let layout: TapLayout
    private let mix: [ChannelMix]
    /// The most the mix can raise a signal. Above 1, it can exceed full scale without any boost.
    private let mixGain: Float
    /// Room for the channels being mixed, so rendering doesn't allocate it.
    private let sources: UnsafeMutablePointer<Channel>
    private let stereoPair: StereoPair
    private let maxGainStep: Float
    private let limiterRelease: Float
    private let silenceLimit: Float

    // Only touched by the audio thread. Starts at zero so a new route fades in: an app can be in
    // the middle of a song when the route takes over.
    private var currentGain: Float = 0
    private var hasHeardSound = false
    private var nextOutputTime: Float64?
    private let skips = AudioRenderer.skips // Reached here, the audio thread never initializes it.
    private var limiter: Float = 1
    private var zeros: UInt32 = 0
    /// How loud it was just now, forgotten in about a millisecond, and in general, in 40.
    private var tail: Float = 0
    private var loudness: Float = 0
    private var holes: HoleDetector
    private var scattered: ScatteredHoleDetector

    /// 120 dB below full scale. What macOS leaves behind when it resamples silence isn't always zero.
    static let inaudible: Float = 1e-6
    /// Below this, a sound that stops was already too quiet to matter.
    fileprivate static let audibleCut: Float = 0.0005
    /// A wave can touch zero for a sample or two.
    private static let shortestCut: UInt32 = 8

    /// Without a mix, the tap is taken as already stereo (or mono).
    init(layout: TapLayout, mix: [ChannelMix]? = nil, stereoPair: StereoPair, sampleRate: Double, gain: Float) {
        let rate = Float(sampleRate > 0 ? sampleRate : 48_000)
        let mix = mix ?? ChannelMix.stereo(channelCount: layout.channelCount)
        self.layout = layout
        self.mix = mix
        mixGain = max(mix.reduce(0) { $0 + $1.left }, mix.reduce(0) { $0 + $1.right })
        sources = .allocate(capacity: max(1, mix.count))
        self.stereoPair = stereoPair
        self.gain = AtomicCell(gain)
        equalizer = AppEqualizer(sampleRate: Double(rate))
        maxGainStep = 1 / (rate * 0.015)
        limiterRelease = 1 - exp(-1 / (rate * 0.1))
        silenceLimit = rate / 2
        holes = HoleDetector(sampleRate: rate)
        scattered = ScatteredHoleDetector(sampleRate: Double(rate))
    }

    deinit {
        sources.deallocate()
        holes.deallocate()
        scattered.deallocate()
    }

    /// The very first render makes Swift allocate a few type descriptions. Reading this gets
    /// that over with before the audio thread is involved.
    static let warmUp: Void = {
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: 2)
        samples.initialize(repeating: 0, count: 2)
        let list = AudioBufferList.allocate(maximumBuffers: 1)
        list[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 8, mData: samples)
        let renderer = AudioRenderer(layout: TapLayout(firstBuffer: 0, bufferCount: 1, channelCount: 2), stereoPair: .standard, sampleRate: 48_000, gain: 1)
        renderer.render(input: list, output: list)
        for preset in [EqualizerPreset.bass, .voice] {
            renderer.equalizer.gains = preset.gains
            _ = renderer.equalizer.beginBuffer(fades: true)
            renderer.equalizer.process(&samples[0], &samples[1])
            renderer.equalizer.endBuffer()
        }
        free(list.unsafeMutablePointer)
        samples.deallocate()
    }()

    private struct Channel {
        var samples: UnsafeMutablePointer<Float>
        var stride: Int
        var frames: Int
    }

    /// `outputTime` is where in the device's timeline the output goes.
    func render(input: UnsafeMutableAudioBufferListPointer, output: UnsafeMutableAudioBufferListPointer, outputTime: Float64? = nil) {
        callbacks.increment()
        if let outputTime, let first = output.first {
            if let nextOutputTime, nextOutputTime != outputTime { skips.increment() }
            nextOutputTime = outputTime + Float64(Int(first.mDataByteSize) / (MemoryLayout<Float>.size * max(1, Int(first.mNumberChannels))))
        }

        var outputChannels = 0
        for buffer in output {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
            outputChannels += Int(buffer.mNumberChannels)
        }

        guard outputChannels > 0,
              var frames = findSources(in: input)
        else {
            level.float = 0
            return
        }

        let isMono = outputChannels == 1
        let pairFits = stereoPair.left < outputChannels && stereoPair.right < outputChannels
        let pair = pairFits ? stereoPair : .standard
        let left = Self.channel(isMono ? 0 : pair.left, in: output, from: 0, count: output.count)
        let right = isMono ? nil : Self.channel(pair.right, in: output, from: 0, count: output.count)

        if let left { frames = min(frames, left.frames) }
        if let right { frames = min(frames, right.frames) }

        let target = max(0, gain.float)
        // Before the first sound there's nothing to fade from.
        let isEqualizing = equalizer.beginBuffer(fades: hasHeardSound)
        var peak: Float = 0

        for frame in 0..<frames {
            var l: Float = 0, r: Float = 0
            for index in 0..<mix.count {
                let sample = sources[index].samples[frame * sources[index].stride]
                guard sample.isFinite else { continue }
                l += sample * mix[index].left
                r += sample * mix[index].right
            }
            let samplePeak = max(abs(l), abs(r))
            peak = max(peak, samplePeak)
            if samplePeak > Self.inaudible {
                zeros = 0
                tail = max(samplePeak, tail * 0.98)
                loudness = max(samplePeak, loudness * 0.9995)
            } else {
                if zeros < .max { zeros += 1 }
                if zeros == Self.shortestCut {
                    if tail > max(Self.audibleCut, loudness * 0.05) { cuts.increment() }
                    tail = 0
                }
            }
            let isQuiet = samplePeak < loudness * HoleDetector.quiet
            holes.add(samplePeak, isQuiet: isQuiet, at: frame)
            if scattered.add(samplePeak, loudness: loudness, isQuiet: isQuiet, at: frame) {
                cuts.add(UInt32(ScatteredHoleDetector.enough))
                scatteredHoles.increment()
            }

            // The tap takes a few buffers to deliver. The fade-in waits for it, or it would be
            // over before the sound starts.
            if !hasHeardSound {
                guard samplePeak > 0 else { continue }
                hasHeardSound = true
            }

            // Move towards the target gradually: a sudden jump is an audible click.
            let delta = target - currentGain
            if delta != 0 {
                currentGain = abs(delta) <= maxGainStep ? target : currentGain + (delta > 0 ? maxGainStep : -maxGainStep)
            }

            // After everything that looks at the app's own sound: the meter, and the search for
            // broken taps, that a filter still ringing would hide.
            var outputPeak = samplePeak
            if isEqualizing {
                equalizer.process(&l, &r)
                outputPeak = max(abs(l), abs(r))
            }

            // Boosting above 100%, equalizing, or adding channels together, can exceed full scale.
            // Turn the whole signal down just enough instead of letting the device clip it. Stereo
            // at 100% or below, without equalizer, is never touched.
            let canExceed = isEqualizing || currentGain * mixGain > 1
            if canExceed, outputPeak * currentGain * limiter > 1 {
                limiter = 1 / (outputPeak * currentGain)
            } else if limiter < 1 {
                limiter += (1 - limiter) * limiterRelease
                if limiter > 0.9999 { limiter = 1 }
            }

            let scale = currentGain * limiter
            l *= scale
            r *= scale
            if canExceed {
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

        if let holed = holes.endBuffer(frames: frames, isSounding: peak > Self.audibleCut, loudness: loudness) {
            if holed > 0 { cuts.add(holed) }
            holeChecks.increment()
        }
        scattered.endBuffer(frames: frames)
        if isEqualizing { equalizer.endBuffer() }
        level.float = peak
        if peak > Self.inaudible { sounded.increment() }
        silence.float = Float(zeros)
    }

    /// Points `sources` at the channels to mix and returns how many frames they have. Reads only
    /// from the tap's own buffers. If the layout doesn't match what was agreed when the route was
    /// created, stay silent rather than risk playing a microphone.
    private func findSources(in input: UnsafeMutableAudioBufferListPointer) -> Int? {
        guard layout.firstBuffer >= 0, layout.bufferCount > 0,
              layout.firstBuffer + layout.bufferCount == input.count else { return nil }
        var channels = 0
        for i in 0..<layout.bufferCount { channels += Int(input[layout.firstBuffer + i].mNumberChannels) }
        guard channels == layout.channelCount else { return nil }
        var frames = Int.max
        for index in 0..<mix.count {
            guard let source = Self.channel(mix[index].channel, in: input, from: layout.firstBuffer, count: layout.bufferCount) else { return nil }
            sources[index] = source
            frames = min(frames, source.frames)
        }
        return mix.isEmpty ? nil : frames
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
