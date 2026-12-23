import CoreAudio
import XCTest

/// Runs the real render code against synthetic buffers shaped like each kind of device.
final class AudioRendererTests: XCTestCase {
    private let sampleRate = 48_000.0
    private let framesPerBuffer = 512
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
        XCTAssertEqual(try ProcessRouter.tapLayout(tapFormat: tapFormat(), aggregateInputStreams: [2]), stereoTap)
        XCTAssertEqual(try ProcessRouter.tapLayout(tapFormat: tapFormat(), aggregateInputStreams: [1, 4, 2]),
                       TapLayout(firstBuffer: 2, bufferCount: 1, channelCount: 2))
        XCTAssertEqual(try ProcessRouter.tapLayout(tapFormat: tapFormat(interleaved: false), aggregateInputStreams: [1, 1, 1]),
                       TapLayout(firstBuffer: 1, bufferCount: 2, channelCount: 2))
        XCTAssertThrowsError(try ProcessRouter.tapLayout(tapFormat: tapFormat(), aggregateInputStreams: []))
        XCTAssertThrowsError(try ProcessRouter.tapLayout(tapFormat: tapFormat(), aggregateInputStreams: [2, 1]))
    }

    // MARK: Volume

    func testFullVolumeIsBitExactAfterTheFadeIn() {
        let samples: (Int) -> Float = { Float(sin(Double($0) * 0.7)) * 0.9 }
        let output = render(streams: [2], left: samples, right: samples, buffers: 8)
        for frame in 1000..<output[0].count { XCTAssertEqual(output[0][frame], samples(frame)) }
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

    private func tapFormat(interleaved: Bool = true) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | (interleaved ? 0 : kAudioFormatFlagIsNonInterleaved),
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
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
