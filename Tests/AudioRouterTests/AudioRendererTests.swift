import Accelerate
import CoreAudio
import XCTest

/// Runs the real render code against synthetic buffers shaped like each kind of device.
final class AudioRendererTests: XCTestCase {
    private let sampleRate = 48_000.0
    private var framesPerBuffer = 512
    private let stereoTap = TapLayout(firstBuffer: 0, bufferCount: 1, channelCount: 2)

    // MARK: Channel layouts

    func testToneKeepsItsPitchOnEveryOutputLayout() {
        let layouts: [(name: String, streams: [Int], pair: StereoPair)] = [
            ("mono, like Bluetooth during a call", [1], .standard),
            ("stereo", [2], .standard),
            ("8 interleaved channels", [8], .standard),
            ("two mono streams", [1, 1], .standard),
            ("stereo + stereo streams", [2, 2], .standard),
        ]
        for layout in layouts {
            let output = render(streams: layout.streams, pair: layout.pair)
            for channel in 0..<min(2, layout.streams.reduce(0, +)) {
                XCTAssertEqual(frequency(output[channel]), 1000, accuracy: 10, "\(layout.name), channel \(channel)")
            }
        }
    }

    func testLeftAndRightGoToThePreferredChannelsAndTheRestStaySilent() {
        let output = render(streams: [8], pair: StereoPair(left: 2, right: 5), left: { _ in 0.25 }, right: { _ in -0.5 })
        XCTAssertEqual(output[2].last!, 0.25, accuracy: 1e-6)
        XCTAssertEqual(output[5].last!, -0.5, accuracy: 1e-6)
        for channel in [0, 1, 3, 4, 6, 7] { XCTAssertTrue(output[channel].allSatisfy { $0 == 0 }) }
    }

    func testPreferredChannelsThatDoNotExistFallBackToTheFirstTwo() {
        let output = render(streams: [2], pair: StereoPair(left: 6, right: 7), left: { _ in 0.25 }, right: { _ in -0.5 })
        XCTAssertEqual(output[0].last!, 0.25, accuracy: 1e-6)
        XCTAssertEqual(output[1].last!, -0.5, accuracy: 1e-6)
    }

    func testMonoOutputMixesBothChannels() {
        let output = render(streams: [1], left: { _ in 0.5 }, right: { _ in 0.25 })
        XCTAssertEqual(output[0].last!, 0.375, accuracy: 1e-6)
    }

    // MARK: Microphones

    func testNoMicrophoneSampleReachesTheOutput() {
        for micStreams in [[1], [2], [1, 1], [4]] {
            let layout = TapLayout(firstBuffer: micStreams.count, bufferCount: 1, channelCount: 2)
            // The mic is a constant; the app is silent. Anything non-zero is the mic.
            let output = render(inputStreams: micStreams + [2], layout: layout, streams: [2], left: { _ in 0 }, right: { _ in 0 }, microphone: 0.111)
            XCTAssertTrue(output.joined().allSatisfy { $0 == 0 }, "mic streams \(micStreams)")

            let tone = render(inputStreams: micStreams + [2], layout: layout, streams: [2], microphone: 0.111)
            XCTAssertEqual(frequency(tone[0]), 1000, accuracy: 10, "mic streams \(micStreams)")
        }
    }

    func testDisabledMicrophoneStreamWithNoDataIsIgnored() {
        let layout = TapLayout(firstBuffer: 1, bufferCount: 1, channelCount: 2)
        let output = render(inputStreams: [1, 2], layout: layout, streams: [2], microphone: nil)
        XCTAssertEqual(frequency(output[0]), 1000, accuracy: 10)
    }

    func testUnexpectedInputLayoutIsSilentInsteadOfGuessing() {
        // Agreed on one input buffer, but the device now reports a mic in front of it.
        let extraBuffer = render(inputStreams: [2, 2], layout: stereoTap, streams: [2], microphone: 0.111)
        XCTAssertTrue(extraBuffer.joined().allSatisfy { $0 == 0 })
        let wrongChannels = render(inputStreams: [1], layout: stereoTap, streams: [2], microphone: nil)
        XCTAssertTrue(wrongChannels.joined().allSatisfy { $0 == 0 })
    }

    func testTapLayoutPutsTheTapAfterTheDeviceInputs() throws {
        XCTAssertEqual(try layout(device: [], aggregate: [2]), stereoTap)
        XCTAssertEqual(try layout(device: [1, 4], aggregate: [1, 4, 2]), TapLayout(firstBuffer: 2, bufferCount: 1, channelCount: 2))
        XCTAssertEqual(try layout([tapFormat(interleaved: false)], device: [1], aggregate: [1, 1, 1]),
                       TapLayout(firstBuffer: 1, bufferCount: 2, channelCount: 2))
        XCTAssertEqual(try layout([tapFormat(channels: 8), tapFormat()], device: [2], aggregate: [2, 8, 2]),
                       TapLayout(firstBuffer: 1, bufferCount: 2, channelCount: 10))
    }

    /// The dangerous one is the first: a stereo microphone looks exactly like the tap.
    func testMicrophoneIsNeverTakenForAMissingTap() {
        XCTAssertThrowsError(try layout(device: [2], aggregate: [2]))
        XCTAssertThrowsError(try layout(device: [2, 2], aggregate: [2, 2]))
        XCTAssertThrowsError(try layout(device: [], aggregate: [2, 2]), "an input that wasn't there a moment ago")
        XCTAssertThrowsError(try layout(device: [], aggregate: []))
        XCTAssertThrowsError(try layout(device: [2], aggregate: [2, 1]))
        XCTAssertThrowsError(try layout([], device: [2], aggregate: [2]))
    }

    private func layout(_ taps: [AudioStreamBasicDescription]? = nil, device: [Int], aggregate: [Int]) throws -> TapLayout {
        try ProcessRouter.tapLayout(tapFormats: taps ?? [tapFormat()], deviceInputStreams: device, aggregateInputStreams: aggregate)
    }

    // MARK: Apps playing on a multichannel device

    func testStereoAppOnAMultichannelDeviceKeepsItsLevel() {
        for channels in [6, 8, 16] {
            let heard = downmixed(streams: [channels]) { [0.25, -0.5][safe: $0] ?? 0 }
            XCTAssertEqual(heard.left, 0.25, accuracy: 1e-6, "\(channels) channels")
            XCTAssertEqual(heard.right, -0.5, accuracy: 1e-6, "\(channels) channels")
        }
        // The device wants stereo on channels 3 and 4.
        let moved = downmixed(streams: [2, 2], pair: StereoPair(left: 2, right: 3)) { [0, 0, 0.25, -0.5][$0] }
        XCTAssertEqual(moved.left, 0.25, accuracy: 1e-6)
        XCTAssertEqual(moved.right, -0.5, accuracy: 1e-6)
    }

    func testSurroundIsMixedIntoStereo() {
        let labels = [kAudioChannelLabel_Left, kAudioChannelLabel_Right, kAudioChannelLabel_Center,
                      kAudioChannelLabel_LFEScreen, kAudioChannelLabel_LeftSurround, kAudioChannelLabel_RightSurround]
        let expected: [(Float, Float)] = [(0.2, 0), (0, 0.2), (0.1414, 0.1414), (0, 0), (0.1414, 0), (0, 0.1414)]
        for (channel, level) in expected.enumerated() {
            let heard = downmixed(streams: [6], labels: labels) { $0 == channel ? 0.2 : 0 }
            XCTAssertEqual(heard.left, level.0, accuracy: 1e-3, "channel \(channel)")
            XCTAssertEqual(heard.right, level.1, accuracy: 1e-3, "channel \(channel)")
        }
    }

    func testAddingLoudChannelsNeverExceedsFullScale() {
        let heard = downmixed(streams: [8]) { _ in 0.9 }
        XCTAssertLessThanOrEqual(heard.left, 1)
        XCTAssertGreaterThan(heard.left, 0.95)
    }

    func testChannelLayoutsAreRead() {
        XCTAssertEqual(ChannelLayoutReader.labels([]), [])
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
        layout.mNumberChannelDescriptions = 1
        layout.mChannelDescriptions.mChannelLabel = kAudioChannelLabel_Center
        XCTAssertEqual(ChannelLayoutReader.labels(withUnsafeBytes(of: layout) { Array($0) }), [kAudioChannelLabel_Center])
        layout.mNumberChannelDescriptions = 9 // More than there are.
        XCTAssertEqual(ChannelLayoutReader.labels(withUnsafeBytes(of: layout) { Array($0) }), [])
    }

    /// The last stereo frame heard when an app plays a constant on each channel of a device that
    /// has these streams, with a microphone in front.
    private func downmixed(streams: [Int], pair: StereoPair = .standard, labels: [AudioChannelLabel] = [],
                           _ value: (Int) -> Float) -> (left: Float, right: Float) {
        let channels = streams.reduce(0, +)
        let renderer = AudioRenderer(
            layout: TapLayout(firstBuffer: 1, bufferCount: streams.count, channelCount: channels),
            mix: ChannelMix.downmix(channelCount: channels, pair: pair, labels: labels),
            stereoPair: .standard, sampleRate: sampleRate, gain: 1)
        let input = allocate([2] + streams), output = allocate([2])
        defer { free(input); free(output) }
        var first = -2
        for buffer in input {
            let data = buffer.mData!.assumingMemoryBound(to: Float.self), count = Int(buffer.mNumberChannels)
            for sample in 0..<(count * framesPerBuffer) { data[sample] = first < 0 ? 0.111 : value(first + sample % count) }
            first += count
        }
        for _ in 0..<8 { renderer.render(input: input, output: output) }
        let heard = output[0].mData!.assumingMemoryBound(to: Float.self)
        return (heard[2 * framesPerBuffer - 2], heard[2 * framesPerBuffer - 1])
    }

    // MARK: Volume

    func testFullVolumeIsBitExactAfterTheFadeIn() {
        let samples: (Int) -> Float = { Float(sin(Double($0) * 0.7)) * 0.9 }
        let output = render(streams: [2], left: samples, right: samples, buffers: 8)
        for frame in 1000..<output[0].count { XCTAssertEqual(output[0][frame], samples(frame)) }
    }

    func testFadeInWaitsForTheFirstSound() {
        // The tap's first buffers are empty, and then the song comes in halfway through a wave.
        let start = 5 * framesPerBuffer + 100
        let output = render(streams: [2], left: { $0 < start ? 0 : 1 }, right: { $0 < start ? 0 : 1 })[0]
        let largestStep = zip(output, output.dropFirst()).map { abs($0 - $1) }.max()!
        XCTAssertLessThan(largestStep, 0.002)
        XCTAssertEqual(output.last!, 1)
    }

    func testSkippedAudioIsCounted() {
        let renderer = makeRenderer(gain: 1), input = allocate([2]), output = allocate([2])
        defer { free(input); free(output) }
        let before = AudioRenderer.skips.count, frames = Double(framesPerBuffer)
        for time in [100.0, 101, 102] { renderer.render(input: input, output: output, outputTime: time * frames) }
        XCTAssertEqual(AudioRenderer.skips.count, before)
        for time in [104.0, 105] { renderer.render(input: input, output: output, outputTime: time * frames) }
        XCTAssertEqual(AudioRenderer.skips.count, before + 1)
    }

    /// What a tap does when it loses its place, against what music and pauses do.
    func testSoundThatStopsDeadIsCounted() {
        let song: (Int) -> Float = { Float(sin(Double($0) * 0.05)) * 0.3 }
        func cuts(buffers: Int = 60, _ sample: @escaping (Int) -> Float) -> (count: UInt32, isSilent: Bool) {
            let renderer = makeRenderer(gain: 1)
            _ = run(renderer, inputStreams: [2], streams: [2], left: sample, right: sample, microphone: nil, buffers: buffers)
            return (renderer.cuts.count, renderer.isSilent)
        }
        XCTAssertTrue(cuts(song) == (0, false))
        XCTAssertTrue(cuts { _ in 0 } == (0, true), "silent from the start")
        XCTAssertTrue(cuts { $0 < 5000 ? song($0) : 0 } == (1, true), "it never comes back")
        XCTAssertTrue(cuts { $0 < 5000 ? song($0) : 1e-9 } == (1, true), "it never comes back, but leaves a trace")
        // Measured on macOS 26: 40 dB in 16 samples, and some 50 more until there's nothing left.
        XCTAssertTrue(cuts { $0 < 5000 ? song($0) : song($0) * pow(10, -Float($0 - 5000) / 8) } == (1, true), "the way a tap does it")
        XCTAssertTrue(cuts { ($0 < 5000 ? song($0) : song($0) * pow(10, -Float($0 - 5000) / 8)) / 30 } == (1, true), "with quiet music too")
        XCTAssertTrue(cuts { song($0) * max(0, 1 - max(0, Float($0) - 5000) / 960) } == (0, true), "a fade of 20 ms, like many players when pausing")
        XCTAssertTrue(cuts { $0 < 5000 ? 0 : song($0) } == (0, false), "starting isn't a cut")
        XCTAssertTrue(cuts { (5000..<5480).contains($0) ? 0 : song($0) } == (1, false), "it comes back")
        XCTAssertTrue(cuts { $0 % 1000 < 24 ? song($0) : 0 }.count > 20, "only bits of it are left")
        XCTAssertTrue(cuts { song($0) * max(0, 1 - Float($0) / 5000) } == (0, true), "fading out")
        XCTAssertTrue(cuts { $0 % 100 < 4 ? 0 : song($0) } == (0, false), "touching zero")
    }

    // MARK: Holes in every buffer

    /// Captured from macOS 26 after freezes of some 50 ms: the end of each buffer hasn't arrived when
    /// it's read, and macOS resamples the result. Short holes come out full of its filter's ringing.
    func testHoleInEveryBufferIsCounted() {
        let sounds: [(String, (Int) -> Float)] = [("tone", tone(1000)), ("chord", chord), ("noise", noise)]
        for (name, sound) in sounds {
            for missing in [12, 24, 40, 120] {
                for late in [1.0, 0.8] {
                    // Not always: some buffers arrive in time.
                    let broken = resampled { [framesPerBuffer, noise] frame in
                        let isLate = Double(noise(frame / framesPerBuffer + 7) + 0.5) < late
                        return isLate && frame % framesPerBuffer >= framesPerBuffer - missing ? 0 : sound(frame)
                    }
                    XCTAssertGreaterThanOrEqual(cuts(broken), RoutingManager.brokenTapCuts, "\(name), \(missing) samples missing, \(late)")
                }
            }
            XCTAssertEqual(cuts(resampled(sound)), 0, name)
        }
    }

    /// In small buffers a hole takes up most of it and still leaves no silence.
    func testHolesAreFoundInBuffersOfAnySize() {
        for (frames, holes) in [(64, [16, 32, 40]), (128, [16, 40, 64]), (240, [24, 64]), (1024, [24, 64]), (4096, [24, 64])] {
            framesPerBuffer = frames
            for missing in holes {
                let broken = resampled { [chord] in $0 % frames >= frames - missing ? 0 : chord($0) }
                XCTAssertGreaterThanOrEqual(cuts(broken), RoutingManager.brokenTapCuts, "\(missing) of \(frames)")
            }
        }
    }

    /// What failed in real audio: the tap is at the limit and only some buffers have the hole, spread out
    /// or in bursts. Holes of 28 samples, resampled, sound like the 1.7 to 2 ms of those cuts.
    func testHolesInSomeBuffersAreCounted() {
        for (name, sound) in [("tone", tone(1000)), ("chord", chord), ("noise", noise)] {
            let samples = (0..<400_000).map(sound)
            // Fewer holes take longer to find.
            for (percent, seconds) in [(5, 8), (10, 2.5), (20, 1.5), (30, 1.2), (50, 1), (60, 1)] {
                for isInBursts in [false, true] {
                    let broken = holed(samples, seconds: seconds, percent: percent, isInBursts: isInBursts)
                    XCTAssertGreaterThanOrEqual(cuts(broken, seconds: seconds), RoutingManager.brokenTapCuts, "\(name), \(percent) %, bursts \(isInBursts)")
                }
            }
        }
    }

    func testHolesInSomeBuffersAreFoundWithAnySize() {
        let samples = (0..<400_000).map(chord)
        for (frames, percent, seconds) in [(64, 5, 1.5), (128, 5, 2.0), (240, 5, 2.5), (480, 5, 4.5), (1024, 10, 8), (4096, 30, 8)] {
            framesPerBuffer = frames
            let broken = holed(samples, seconds: seconds, percent: percent)
            XCTAssertGreaterThanOrEqual(cuts(broken, seconds: seconds), RoutingManager.brokenTapCuts, "\(percent) % of buffers of \(frames)")
        }
    }

    /// How much of the buffer arrives late changes, and with it one end of the hole.
    func testHolesOfDifferentLengthsAreCounted() {
        let samples = (0..<400_000).map(chord), frames = framesPerBuffer, seconds = 2.0
        for isEndFixed in [true, false] {
            let broken = holed(samples, seconds: seconds) { frame in
                let buffer = frame / frames, place = frame % frames
                guard buffer % 10 == 0 else { return false }
                let length = 28 + buffer / 10 * 7 % 11 // 28 to 38, in no order.
                return isEndFixed ? place >= frames - length : (470..<470 + length).contains(place)
            }
            XCTAssertGreaterThanOrEqual(cuts(broken, seconds: seconds), RoutingManager.brokenTapCuts, "the end stays: \(isEndFixed)")
        }
    }

    /// A stall now and then isn't a broken tap, nor are holes that move about, as in a chopped sound.
    func testFewHolesOrHolesAnywhereAreNotABrokenTap() {
        let samples = (0..<400_000).map(chord), seconds = 6.0
        XCTAssertEqual(cuts(holed(samples, seconds: seconds, percent: 1), seconds: seconds), 0)
        XCTAssertEqual(cuts(holed(samples, seconds: seconds) { $0 % 2391 < 28 }, seconds: seconds), 0)
        // At two places of the buffer, like a note an octave above it.
        let frames = framesPerBuffer
        XCTAssertEqual(cuts(holed(samples, seconds: seconds) { $0 / frames % 4 == 0 && $0 % 256 < 28 }, seconds: seconds), 0)
    }

    /// The end of those buffers, missing. The bursts are of four.
    private func holed(_ samples: [Float], seconds: Double, percent: Int, isInBursts: Bool = false) -> (Int) -> Float {
        let frames = framesPerBuffer, burst = isInBursts ? 4 : 1
        return holed(samples, seconds: seconds) { frame in
            let turn = frame / frames / burst
            let isLate = (turn + 1) * percent / 100 > turn * percent / 100
            return isLate && frame % frames >= frames - 28
        }
    }

    private func holed(_ samples: [Float], seconds: Double, isMissing: (Int) -> Bool) -> (Int) -> Float {
        resampled({ isMissing($0) ? 0 : samples[$0] }, count: Int(seconds * sampleRate) + 100)
    }

    /// Voices, calls and games are full of short silences.
    func testPausesDoNotHideHoles() {
        for (period, pause) in [(38_400, 1440), (12_000, 4800), (24_000, 12_000)] { // 30 ms every 0.8 s, and more.
            let frames = framesPerBuffer
            func words(_ frame: Int) -> Float { frame % period < pause ? 0 : chord(frame) }
            let broken = resampled { $0 % frames >= frames - 24 ? 0 : words($0) }
            // Each pause that stops dead is a cut. The holes are many more.
            XCTAssertGreaterThan(cuts(broken, seconds: 5), cuts(resampled(words), seconds: 5) + 30, "\(pause) of \(period)")
        }
    }

    func testMusicIsNotTakenForHoles() {
        // Each one spelled out: together they take the compiler too long.
        let rate = sampleRate, chord = chord, noise = noise, bass = tone(55)
        func beat(_ perMinute: Double, _ length: Double) -> (Int) -> Float {
            let period = 60 / perMinute
            return { (frame: Int) -> Float in
                let time = (Double(frame) / rate).truncatingRemainder(dividingBy: period)
                return Float(exp(-time / length))
            }
        }
        let kick = beat(125, 0.08), hat = beat(500, 0.02), click = beat(5625, 0.002) // One per buffer.
        func drums(_ frame: Int) -> Float {
            let low: Float = kick(frame) * bass(frame) * 2
            let high: Float = hat(frame) * noise(frame)
            return low + high
        }
        func drumsOverAChord(_ frame: Int) -> Float {
            let level: Float = kick(frame) + 0.1
            return level * noise(frame) + chord(frame)
        }
        func fastHats(_ frame: Int) -> Float {
            let hats: Float = click(frame) * noise(frame)
            return hats + chord(frame) * 0.3
        }
        func tremolo(_ frame: Int) -> Float {
            let phase: Double = Double(frame) / rate * 2 * .pi * 8
            return chord(frame) * Float(0.5 + sin(phase) / 2)
        }
        var sounds: [(String, (Int) -> Float)] = [
            ("drums", drums), ("drums over a chord", drumsOverAChord), ("hats as fast as the buffers", fastHats),
            ("tremolo", tremolo), ("chord", chord), ("noise", noise),
        ]
        let frequencies: [Double] = [46.25, 50, 93, 94, 375, 440, 750, 1000, 1500, 3000, 6000, 12_000]
        for frequency in frequencies { sounds.append(("\(frequency) Hz", tone(frequency))) }
        for (name, sound) in sounds { XCTAssertEqual(cuts(sound), 0, name) }
        // Low tones that cross zero at the same place of every buffer.
        for (frequency, frames) in [(50.0, 480), (60, 400), (100, 240), (46.875, 512), (23.4375, 1024), (187.5, 128), (375, 64), (750, 32)] {
            framesPerBuffer = frames
            for phase in [0, frames / 3] {
                XCTAssertEqual(cuts { [tone] in tone(frequency)($0 + phase) }, 0, "\(frequency) Hz in buffers of \(frames)")
            }
        }
    }

    func testOneGlitchIsNotAHoleInEveryBuffer() {
        let sound = resampled { [chord] in (60_000..<60_020).contains($0) ? 0 : chord($0) }
        XCTAssertLessThan(cuts(sound), RoutingManager.brokenTapCuts)
    }

    private func tone(_ frequency: Double) -> (Int) -> Float { { [sampleRate] in Float(sin(2 * .pi * frequency * Double($0) / sampleRate) * 0.25) } }
    private var chord: (Int) -> Float {
        let notes = [110, 277.18, 329.63, 880].map(tone)
        return { frame in notes.reduce(0) { $0 + $1(frame) } / 2 }
    }
    private var noise: (Int) -> Float {
        { frame in
            var bits = UInt64(frame) &* 0x9E37_79B9_7F4A_7C15
            bits = (bits ^ (bits >> 30)) &* 0xBF58_476D_1CE4_E5B9
            bits = (bits ^ (bits >> 27)) &* 0x94D0_49BB_1331_11EB
            return Float((bits ^ (bits >> 31)) >> 40) / Float(1 << 24) - 0.5
        }
    }

    /// Half a sample late, as with two clocks that differ a little.
    private func resampled(_ sound: (Int) -> Float, count: Int = 400_000) -> (Int) -> Float {
        let reach = 28
        let filter = (-reach...reach).map { offset -> Float in
            let x = (Double(offset) - 0.5) * .pi
            return Float(sin(x) / x * pow(cos(x / Double(2 * reach + 2)), 2))
        }
        let result = vDSP.convolve((0..<count).map(sound), withKernel: filter)
        return { result[$0] }
    }

    /// Without a duration, two windows of the detector.
    private func cuts(_ sound: (Int) -> Float, seconds: Double? = nil) -> UInt32 {
        let renderer = makeRenderer(gain: 1)
        let buffers = seconds.map { Int($0 * sampleRate) / framesPerBuffer } ?? max(97, 100_000 / framesPerBuffer)
        let samples = (0..<(framesPerBuffer * buffers)).map(sound)
        _ = run(renderer, inputStreams: [2], streams: [2], left: { samples[$0] }, right: { samples[$0] }, microphone: nil, buffers: buffers)
        return renderer.cuts.count
    }

    /// Tells an app that has been heard since the last look, however briefly, from one that hasn't.
    func testOnlyBuffersWithSoundAreCounted() {
        let renderer = makeRenderer(gain: 0)
        func play(_ sample: Float) -> UInt32 {
            _ = run(renderer, inputStreams: [2], streams: [2], left: { _ in 0 }, right: { _ in sample }, microphone: nil, buffers: 3)
            return renderer.soundCount
        }
        XCTAssertEqual([0, 0.3, 0, 1e-9, 0.3].map(play), [0, 3, 3, 3, 6])
        XCTAssertEqual(renderer.callbacks.count, 15)
    }

    func testVolumeChangesRampInsteadOfJumping() {
        let renderer = makeRenderer(gain: 1)
        _ = run(renderer, inputStreams: [2], streams: [2], left: { _ in 1 }, right: { _ in 1 }, microphone: nil, buffers: 4)
        renderer.gain.float = 0
        let output = run(renderer, inputStreams: [2], streams: [2], left: { _ in 1 }, right: { _ in 1 }, microphone: nil, buffers: 4)[0]
        let largestStep = zip([1] + output, output).map { abs($0 - $1) }.max()!
        XCTAssertLessThan(largestStep, 0.002)
        XCTAssertEqual(output.last!, 0)
    }

    func testBoostNeverExceedsFullScaleAndDistortsLessThanClipping() {
        let boosted = Array(render(streams: [2], gain: 1.5, buffers: 40)[0].suffix(4800))
        XCTAssertLessThanOrEqual(boosted.map(abs).max()!, 1)
        XCTAssertGreaterThan(boosted.map(abs).max()!, 0.95)

        let clipped = (0..<4800).map { min(1, max(-1, 1.5 * Float(sin(2 * .pi * 1000 * Double($0) / sampleRate)))) }
        XCTAssertLessThan(distortion(boosted), 0.03)
        XCTAssertGreaterThan(distortion(clipped), 0.1)
    }

    func testBoostMakesQuietAudioLouder() {
        let output = render(streams: [2], left: { _ in 0.2 }, right: { _ in 0.2 }, gain: 1.5, buffers: 8)
        XCTAssertEqual(output[0].last!, 0.3, accuracy: 1e-5)
    }

    func testBrokenSamplesDoNotPoisonTheOutput() {
        let output = render(streams: [2], left: { $0 == 10 ? .nan : 0.5 }, right: { $0 == 20 ? .infinity : 0.5 }, gain: 1.5, buffers: 8)
        XCTAssertTrue(output.joined().allSatisfy(\.isFinite))
        XCTAssertEqual(output[0].last!, 0.75, accuracy: 1e-5)
    }

    func testPeakIsMeasuredBeforeGainAndMute() {
        for gain: Float in [0, 0.1, 2] {
            let renderer = makeRenderer(gain: gain)
            _ = run(renderer, inputStreams: [2], streams: [2], left: { _ in 0.03 }, right: { _ in 0 }, microphone: nil, buffers: 4)
            XCTAssertEqual(renderer.level.float, 0.03, accuracy: 1e-6)
        }
    }

    func testLevelSeesBothChannels() {
        let renderer = makeRenderer(gain: 1)
        _ = run(renderer, inputStreams: [2], streams: [2], left: { _ in 0 }, right: { _ in 0.8 }, microphone: nil, buffers: 1)
        XCTAssertEqual(renderer.level.float, 0.8, accuracy: 1e-6)
        XCTAssertEqual(renderer.callbacks.count, 1)
    }

    // MARK: Threads

    /// Meaningful under Thread Sanitizer: the UI changes gain and reads the level while the
    /// audio thread renders.
    func testGainAndLevelCanBeUsedWhileRendering() {
        let renderer = makeRenderer(gain: 1)
        let done = expectation(description: "audio thread finished")
        Thread.detachNewThread { [self] in
            _ = run(renderer, inputStreams: [2], streams: [2], left: { _ in 0.5 }, right: { _ in 0.5 }, microphone: nil, buffers: 200)
            done.fulfill()
        }
        for step in 0..<2000 {
            renderer.gain.float = Float(step % 150) / 100
            XCTAssertGreaterThanOrEqual(renderer.level.float, 0)
        }
        wait(for: [done], timeout: 20)
    }

    // MARK: Device descriptions

    /// Before 0.3 this wrote past a 24-byte allocation. Address Sanitizer catches a regression.
    func testChannelCountsReadsDevicesWithSeveralStreams() {
        for expected in [[2], [1, 1], [2, 2, 2, 2], Array(repeating: 1, count: 32)] {
            let bytes = AudioBufferList.sizeInBytes(maximumBuffers: expected.count)
            let counts = AudioBufferListReader.channelCounts(byteCount: bytes) { list in
                memset(list, 0, bytes)
                list.pointee.mNumberBuffers = UInt32(expected.count)
                let buffers = UnsafeMutableAudioBufferListPointer(list)
                for (index, channels) in expected.enumerated() {
                    buffers[index] = AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: 0, mData: nil)
                }
                return true
            }
            XCTAssertEqual(counts, expected)
        }
    }

    func testChannelVolumesKeepTheBalance() {
        XCTAssertEqual(VolumeBalance.scaled([0.8, 0.4], to: 0.4), [0.4, 0.2])
        XCTAssertEqual(VolumeBalance.scaled([0.5], to: 0.9), [0.9])
        XCTAssertEqual(VolumeBalance.scaled([0, 0], to: 0.3), [0.3, 0.3])
        XCTAssertEqual(VolumeBalance.scaled([0.2, 0.1], to: 7), [1, 0.5])
        XCTAssertEqual(VolumeBalance.scaled([], to: 0.5), [])
    }

    // MARK: Helpers

    private func tapFormat(channels: UInt32 = 2, interleaved: Bool = true) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | (interleaved ? 0 : kAudioFormatFlagIsNonInterleaved),
            mBytesPerPacket: 4 * channels, mFramesPerPacket: 1, mBytesPerFrame: 4 * channels, mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
    }

    private func makeRenderer(layout: TapLayout? = nil, pair: StereoPair = .standard, gain: Float) -> AudioRenderer {
        AudioRenderer(layout: layout ?? stereoTap, stereoPair: pair, sampleRate: sampleRate, gain: gain)
    }

    private func render(inputStreams: [Int] = [2], layout: TapLayout? = nil, streams: [Int], pair: StereoPair = .standard,
                        left: ((Int) -> Float)? = nil, right: ((Int) -> Float)? = nil, microphone: Float? = nil,
                        gain: Float = 1, buffers: Int = 20) -> [[Float]] {
        let tone: (Int) -> Float = { [sampleRate] in Float(sin(2 * .pi * 1000 * Double($0) / sampleRate)) }
        return run(makeRenderer(layout: layout, pair: pair, gain: gain), inputStreams: inputStreams, streams: streams,
                   left: left ?? tone, right: right ?? tone, microphone: microphone, buffers: buffers)
    }

    /// Feeds `buffers` consecutive buffers through the renderer. The last input stream is the
    /// tap; the others are microphones. Returns the samples of each output channel.
    private func run(_ renderer: AudioRenderer, inputStreams: [Int], streams: [Int],
                     left: (Int) -> Float, right: (Int) -> Float, microphone: Float?, buffers: Int) -> [[Float]] {
        let input = allocate(inputStreams), output = allocate(streams)
        defer { free(input); free(output) }
        var result = [[Float]](repeating: [], count: streams.reduce(0, +))
        for index in inputStreams.indices.dropLast() where microphone == nil {
            input[index].mData?.deallocate()
            input[index].mData = nil
        }
        for block in 0..<buffers {
            for (index, channels) in inputStreams.enumerated() {
                guard let data = input[index].mData?.assumingMemoryBound(to: Float.self) else { continue }
                for frame in 0..<framesPerBuffer {
                    for channel in 0..<channels {
                        let time = block * framesPerBuffer + frame
                        let isTap = index == inputStreams.count - 1
                        data[frame * channels + channel] = isTap ? (channel == 0 ? left(time) : right(time)) : microphone!
                    }
                }
            }
            // Leftovers from the previous cycle must be overwritten, not heard.
            for buffer in output { memset(buffer.mData!, 0x3f, Int(buffer.mDataByteSize)) }
            renderer.render(input: input, output: output)
            var first = 0
            for buffer in output {
                let data = buffer.mData!.assumingMemoryBound(to: Float.self), channels = Int(buffer.mNumberChannels)
                for channel in 0..<channels {
                    result[first + channel].append(contentsOf: (0..<framesPerBuffer).map { data[$0 * channels + channel] })
                }
                first += channels
            }
        }
        return result
    }

    private func allocate(_ streams: [Int]) -> UnsafeMutableAudioBufferListPointer {
        let list = AudioBufferList.allocate(maximumBuffers: streams.count)
        for (index, channels) in streams.enumerated() {
            let count = channels * framesPerBuffer
            let data = UnsafeMutablePointer<Float>.allocate(capacity: count)
            data.initialize(repeating: 0, count: count)
            list[index] = AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(count * 4), mData: data)
        }
        return list
    }

    private func free(_ list: UnsafeMutableAudioBufferListPointer) {
        for buffer in list { buffer.mData?.deallocate() }
        list.unsafeMutablePointer.deallocate()
    }

    /// Counts rising zero crossings after the fade-in.
    private func frequency(_ samples: [Float]) -> Double {
        let steady = Array(samples.dropFirst(1024))
        var crossings: [Int] = []
        for index in 1..<steady.count where steady[index - 1] < 0 && steady[index] >= 0 { crossings.append(index) }
        guard let first = crossings.first, let last = crossings.last, last > first else { return 0 }
        return Double(crossings.count - 1) / Double(last - first) * sampleRate
    }

    /// Energy outside the 1 kHz tone, relative to the total.
    private func distortion(_ samples: [Float]) -> Double {
        var re = 0.0, im = 0.0, total = 0.0
        for (index, sample) in samples.enumerated() {
            let phase = 2 * .pi * 1000 * Double(index) / sampleRate
            re += Double(sample) * cos(phase); im += Double(sample) * sin(phase); total += Double(sample) * Double(sample)
        }
        let tone = 2 * (re * re + im * im) / Double(samples.count)
        return sqrt(max(0, total - tone) / total)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
