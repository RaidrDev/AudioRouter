import CoreAudio
import XCTest

/// The filters themselves, and the renderer with them, against sounds whose result is known.
final class EqualizerFilterTests: XCTestCase {
    private let rate = 48_000.0
    private let frames = 512
    private static let bands = EqualizerSettings.frequencies

    private func gains(_ values: [Int: Float]) -> [Float] {
        var gains = EqualizerSettings.flat
        for (band, gain) in values { gains[band] = gain }
        return gains
    }

    /// Runs a mono sound through the equalizer in buffers, as the renderer does.
    private func play(_ equalizer: AppEqualizer, seconds: Double, rate: Double? = nil, fades: Bool = false,
                      eachBuffer: (Int) -> Void = { _ in }, _ sound: (Int) -> Float) -> [Float] {
        let count = Int(seconds * (rate ?? self.rate)) / frames
        var output: [Float] = []
        output.reserveCapacity(count * frames)
        for buffer in 0..<count {
            eachBuffer(buffer)
            let isActive = equalizer.beginBuffer(fades: fades)
            for frame in buffer * frames..<(buffer + 1) * frames {
                var left = sound(frame), right = left
                if isActive { equalizer.process(&left, &right) }
                output.append(left)
            }
            if isActive { equalizer.endBuffer() }
        }
        return output
    }

    private func tone(_ frequency: Double, rate: Double? = nil, level: Double = 0.1) -> (Int) -> Float {
        let step = 2 * .pi * frequency / (rate ?? self.rate)
        return { Float(sin(step * Double($0)) * level) }
    }

    /// How much louder a tone gets, in dB, once the filters have settled.
    private func measured(_ gains: [Float], at frequency: Double, rate: Double = 48_000) -> Double {
        let equalizer = AppEqualizer(sampleRate: rate), sound = tone(frequency, rate: rate)
        equalizer.gains = gains
        let output = play(equalizer, seconds: 0.8, rate: rate, sound), start = output.count / 2
        // The energy at that frequency alone, over whole waves.
        let waves = (Double(output.count - start) * frequency / rate).rounded(.down)
        let count = Int((waves * rate / frequency).rounded())
        var (re, im, inputRe, inputIm) = (0.0, 0.0, 0.0, 0.0)
        for frame in start..<start + count {
            let phase = 2 * .pi * frequency * Double(frame) / rate
            re += Double(output[frame]) * cos(phase); im += Double(output[frame]) * sin(phase)
            inputRe += Double(sound(frame)) * cos(phase); inputIm += Double(sound(frame)) * sin(phase)
        }
        return 10 * log10((re * re + im * im) / (inputRe * inputRe + inputIm * inputIm))
    }

    private func expected(_ gains: [Float], at frequency: Double, rate: Double = 48_000) -> Double {
        zip(Self.bands, gains).reduce(0) {
            $0 + BandFilter(frequency: $1.0, gain: Double($1.1), sampleRate: rate).response(at: frequency, sampleRate: rate)
        }
    }

    // MARK: Response

    func testEachBandHasItsGainAtItsCentre() {
        for rate in [44_100.0, 48_000] {
            for (band, frequency) in Self.bands.enumerated() {
                for gain: Float in [-12, -3, 6, 12] {
                    XCTAssertEqual(measured(gains([band: gain]), at: frequency, rate: rate), Double(gain), accuracy: 0.05, "\(frequency) Hz at \(rate)")
                }
            }
        }
    }

    func testABandHardlyReachesFarAway() {
        for frequency in [62.5, 125, 8000, 16000] {
            XCTAssertEqual(measured(gains([5: 12]), at: frequency), 0, accuracy: 0.6, "\(frequency) Hz")
        }
        XCTAssertGreaterThan(measured(gains([5: 12]), at: 1200), 8)
    }

    func testSoundMatchesTheFiltersBetweenBandsToo() {
        for preset in EqualizerPreset.allCases {
            for frequency in [45.0, 180, 700, 2900, 11_000] {
                XCTAssertEqual(measured(preset.gains, at: frequency), expected(preset.gains, at: frequency), accuracy: 0.1, "\(preset), \(frequency) Hz")
            }
        }
    }

    func testCutUndoesTheSameBoost() {
        for frequency in stride(from: 40.0, to: 20_000, by: 977) {
            let boost = expected(EqualizerPreset.bass.gains, at: frequency), cut = expected(EqualizerPreset.bass.gains.map(-), at: frequency)
            XCTAssertEqual(boost + cut, 0, accuracy: 1e-9)
        }
    }

    /// Bands next to each other add up. A preset shouldn't lean on the limiter all the time.
    func testPresetsStayGentle() {
        for preset in EqualizerPreset.allCases {
            XCTAssertEqual(preset.gains, EqualizerSettings.valid(preset.gains), "\(preset)")
            let peak = (0...300).map { expected(preset.gains, at: 20 * pow(1000, Double($0) / 300)) }.max()!
            XCTAssertLessThan(peak, 7.5, "\(preset)")
        }
        XCTAssertEqual(Set(EqualizerPreset.allCases.map(\.gains)).count, 6)
        XCTAssertEqual(Set(EqualizerPreset.allCases.map(\.name)).count, 6)
    }

    func testBandsThatDoNotFitInACallAreLeftOut() {
        XCTAssertTrue(BandFilter(frequency: 8000, gain: 12, sampleRate: 16_000).isFlat)
        XCTAssertTrue(BandFilter(frequency: 16_000, gain: 12, sampleRate: 24_000).isFlat)
        XCTAssertEqual(measured(gains([7: 6, 8: 12, 9: 12]), at: 4000, rate: 16_000), 6, accuracy: 0.05)
    }

    // MARK: Stability

    func testPolesStayInsideTheUnitCircle() {
        for rate in [8000.0, 16_000, 44_100, 48_000, 96_000, 192_000] {
            for frequency in Self.bands {
                for gain in [-12.0, -0.5, 0.5, 12] {
                    let filter = BandFilter(frequency: frequency, gain: gain, sampleRate: rate)
                    XCTAssertLessThan(abs(filter.a2), 1)
                    XCTAssertLessThan(abs(filter.a1), 1 + filter.a2 + 1e-15)
                }
            }
        }
    }

    /// Someone shaking every slider: a new set of extreme gains with each buffer, or several.
    func testSurvivesWildChanges() {
        var random = SystemRandomNumberGenerator()
        let equalizer = AppEqualizer(sampleRate: rate)
        let output = play(equalizer, seconds: 10, fades: true, eachBuffer: { _ in
            for _ in 0..<Int.random(in: 0...3, using: &random) {
                equalizer.gains = Self.bands.map { _ in Bool.random(using: &random) ? 12 : Float.random(in: -12...12, using: &random) }
            }
        }) { _ in Float.random(in: -1...1, using: &random) }
        XCTAssertTrue(output.allSatisfy(\.isFinite))
        // All ten bands at the top add up to some 20 dB.
        XCTAssertLessThan(output.map(abs).max()!, 30)
        XCTAssertGreaterThan(output.map(abs).max()!, 1)
    }

    func testChangingABandDoesNotClick() {
        let sound = tone(200, level: 0.5)
        func largestStep(_ output: [Float]) -> Float { zip(output, output.dropFirst()).map { abs($0 - $1) }.max()! }
        let loudest = AppEqualizer(sampleRate: rate)
        loudest.gains = gains([2: 12, 3: 12])
        let steady = largestStep(play(loudest, seconds: 1, sound))
        let equalizer = AppEqualizer(sampleRate: rate)
        let output = play(equalizer, seconds: 1, fades: true, eachBuffer: { buffer in
            if buffer % 7 == 6 { equalizer.gains = equalizer.gains == EqualizerSettings.flat ? self.gains([2: 12, 3: 12]) : EqualizerSettings.flat }
        }, sound)
        XCTAssertLessThan(largestStep(output), steady * 1.15)
    }

    func testAbsurdSamplesAreForgotten() {
        let equalizer = AppEqualizer(sampleRate: rate), sound = tone(1000)
        equalizer.gains = gains([5: 12])
        let output = play(equalizer, seconds: 1) { $0 == 1000 ? .infinity : $0 == 1001 ? .nan : $0 == 3000 ? .greatestFiniteMagnitude : sound($0) }
        XCTAssertTrue(output.suffix(24_000).allSatisfy(\.isFinite))
        XCTAssertEqual(output.suffix(24_000).max()!, 0.398, accuracy: 0.002)
    }

    func testRingingEndsInRealSilence() {
        let equalizer = AppEqualizer(sampleRate: rate)
        equalizer.gains = gains([0: 12, 1: 12])
        let output = play(equalizer, seconds: 3) { $0 < 4800 ? 0.5 : 0 }
        XCTAssertTrue(output.suffix(4800).allSatisfy { $0 == 0 })
    }

    /// With one side silent, the other one's sound must not keep the remains of the silent one alive.
    func testRingingEndsInRealSilenceOnEachSide() {
        for silentLeft in [true, false] {
            let equalizer = AppEqualizer(sampleRate: rate), sound = tone(100, level: 0.5)
            equalizer.gains = gains([0: 12, 1: 12])
            var silent: [Float] = [], loud: [Float] = []
            for buffer in 0..<Int(3 * rate) / frames {
                XCTAssertTrue(equalizer.beginBuffer(fades: false))
                for frame in buffer * frames..<(buffer + 1) * frames {
                    let fading: Float = frame < 4800 ? 0.5 : 0
                    var left = silentLeft ? fading : sound(frame), right = silentLeft ? sound(frame) : fading
                    equalizer.process(&left, &right)
                    silent.append(silentLeft ? left : right)
                    loud.append(silentLeft ? right : left)
                }
                equalizer.endBuffer()
            }
            XCTAssertGreaterThan(silent[4800..<9600].map(abs).max()!, 0.01, "it rings for a while")
            // Forgotten at 1e-15, it never gets to the numbers that are slow to work with.
            XCTAssertFalse(silent.contains { $0 != 0 && abs($0) < 1e-25 }, "silent left: \(silentLeft)")
            XCTAssertTrue(silent.suffix(4800).allSatisfy { $0 == 0 })
            XCTAssertGreaterThan(loud.suffix(4800).max()!, 0.5)
        }
    }

    // MARK: Doing nothing

    func testFlatIsNeverProcessed() {
        let equalizer = AppEqualizer(sampleRate: rate)
        XCTAssertFalse(equalizer.beginBuffer(fades: true))
        equalizer.gains = EqualizerPreset.voice.gains
        XCTAssertTrue(equalizer.beginBuffer(fades: false))
        equalizer.gains = EqualizerSettings.flat
        XCTAssertFalse(equalizer.beginBuffer(fades: false))
    }

    func testTurningItOffGoesBackToTheExactSoundInAMoment() {
        let equalizer = AppEqualizer(sampleRate: rate), sound = tone(100)
        equalizer.gains = EqualizerPreset.bass.gains
        var active: [Bool] = []
        let output = play(equalizer, seconds: 1, fades: true, eachBuffer: { buffer in
            if buffer == 20 { equalizer.gains = EqualizerSettings.flat }
            active.append(equalizer.beginBuffer(fades: true))
        }, sound)
        XCTAssertNotEqual(output[19 * frames + 100], sound(19 * frames + 100))
        for frame in 21 * frames..<output.count { XCTAssertEqual(output[frame], sound(frame)) }
        XCTAssertEqual(active.lastIndex(of: true), 20, "the filters don't run after the fade")
    }

    // MARK: In the renderer

    private func render(_ gains: [Float], volume: Float = 1, buffers: Int = 60, streams: Int = 2, eachBuffer: (Int, AudioRenderer) -> Void = { _, _ in },
                        _ sound: (Int) -> (Float, Float)) -> (left: [Float], right: [Float], renderer: AudioRenderer) {
        let renderer = AudioRenderer(layout: TapLayout(firstBuffer: 0, bufferCount: 1, channelCount: 2), stereoPair: .standard, sampleRate: rate, gain: volume)
        renderer.equalizer.gains = gains
        var input = [Float](repeating: 0, count: 2 * frames), output = [Float](repeating: 0, count: streams * frames)
        var left: [Float] = [], right: [Float] = []
        for buffer in 0..<buffers {
            for frame in 0..<frames { (input[2 * frame], input[2 * frame + 1]) = sound(buffer * frames + frame) }
            eachBuffer(buffer, renderer)
            Self.withLists(&input, 2, &output, streams) { renderer.render(input: $0, output: $1) }
            for frame in 0..<frames {
                left.append(output[streams * frame])
                right.append(output[streams * frame + streams - 1])
            }
        }
        return (left, right, renderer)
    }

    private static func withLists(_ input: inout [Float], _ inputs: Int, _ output: inout [Float], _ outputs: Int,
                                  _ body: (UnsafeMutableAudioBufferListPointer, UnsafeMutableAudioBufferListPointer) -> Void) {
        let source = AudioBufferList.allocate(maximumBuffers: 1), target = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(source.unsafeMutablePointer); free(target.unsafeMutablePointer) }
        input.withUnsafeMutableBytes { input in
            output.withUnsafeMutableBytes { output in
                source[0] = AudioBuffer(mNumberChannels: UInt32(inputs), mDataByteSize: UInt32(input.count), mData: input.baseAddress)
                target[0] = AudioBuffer(mNumberChannels: UInt32(outputs), mDataByteSize: UInt32(output.count), mData: output.baseAddress)
                body(source, target)
            }
        }
    }

    func testFlatIsBitExactThroughTheRenderer() {
        let sound: (Int) -> (Float, Float) = { (Float(sin(Double($0) * 0.7)) * 0.9, Float(sin(Double($0) * 0.31)) * 0.99) }
        let heard = render(EqualizerSettings.flat, sound)
        for frame in 1000..<heard.left.count {
            XCTAssertEqual(heard.left[frame], sound(frame).0)
            XCTAssertEqual(heard.right[frame], sound(frame).1)
        }
    }

    func testChannelsAreEqualizedApart() {
        let low = tone(125), high = tone(8000)
        let heard = render(gains([2: 6, 8: -12])) { (low($0), high($0)) }
        XCTAssertEqual(level(heard.left), 0.1995, accuracy: 0.001)
        XCTAssertEqual(level(heard.right), 0.0251, accuracy: 0.001)
        let mono = render(gains([2: 6]), streams: 1) { (low($0), low($0)) }
        XCTAssertEqual(level(mono.left), 0.1995, accuracy: 0.001)
    }

    /// The height of a wave from its energy: its samples may all miss the top.
    private func level(_ samples: [Float]) -> Float {
        let settled = samples.suffix(9600)
        return (2 * settled.reduce(0) { $0 + $1 * $1 } / Float(settled.count)).squareRoot()
    }

    func testABoostNeverExceedsFullScale() {
        for volume: Float in [0.5, 1, 2] {
            let loud = tone(62.5, level: 1)
            let heard = render([Float](repeating: 12, count: 10), volume: volume, buffers: 120) { (loud($0), loud($0)) }
            XCTAssertLessThanOrEqual(heard.left.map(abs).max()!, 1)
            XCTAssertGreaterThan(heard.left.suffix(9600).max()!, 0.9)
        }
    }

    /// The meter shows the app's own sound, and a tap that breaks has to be noticed all the same.
    func testMeterAndBrokenTapsAreSeenBeforeTheEqualizer() {
        let low = tone(62.5, level: 0.3)
        let heard = render(gains([1: 12])) { $0 < 60 * 512 - 2000 ? (low($0), low($0)) : (0, 0) }
        XCTAssertEqual(heard.renderer.cuts.count, 1)
        XCTAssertEqual(heard.renderer.level.float, 0)
        XCTAssertGreaterThan(heard.left[60 * 512 - 1900].magnitude, 0, "still ringing")
        let playing = render(gains([1: -12])) { (low($0), low($0)) }
        XCTAssertGreaterThan(playing.renderer.level.float, 0.2)
    }

    // MARK: Real time

    func testRenderingWhileTheBandsMoveIsSafe() {
        let equalizer = AppEqualizer(sampleRate: rate), done = AtomicCell(UInt32(0)), finished = expectation(description: "audio thread")
        // The thread sanitizer checks that the filters are handed over properly.
        let thread = Thread {
            var worst: Float = 0, rendered = 0
            while done.count == 0 || rendered < 200 {
                let isActive = equalizer.beginBuffer(fades: true)
                for frame in 0..<64 {
                    var left = Float(sin(Double(frame) * 0.1)), right = -left
                    if isActive { equalizer.process(&left, &right) }
                    worst = max(worst, left.isFinite && right.isFinite ? abs(left + right) : .infinity)
                }
                if isActive { equalizer.endBuffer() }
                rendered += 1
            }
            XCTAssertLessThan(worst, 1e-4)
            finished.fulfill()
        }
        thread.start()
        for step in 0..<20_000 { equalizer.gains = [Float](repeating: Float(step % 25) - 12, count: 10) }
        done.increment()
        wait(for: [finished], timeout: 30)
        // The last one always arrives, however many were skipped.
        let last = [Float](repeating: -5, count: 10)
        equalizer.gains = last
        let heard = play(equalizer, seconds: 1, tone(1000)).suffix(9600).max()!
        XCTAssertEqual(20 * log10(Double(heard) / 0.1), expected(last, at: 1000), accuracy: 0.05)
    }

    func testTheLatestBandsWin() {
        let equalizer = AppEqualizer(sampleRate: rate), sound = tone(1000)
        for gain: Float in [-12, 3, 9, -6, 6] { equalizer.gains = gains([5: gain]) }
        XCTAssertEqual(play(equalizer, seconds: 1, sound).suffix(9600).max()!, 0.1995, accuracy: 0.0005)
    }
}

/// What the user chose, kept and turned into routes.
@MainActor
final class EqualizerRoutingTests: XCTestCase {
    private let scheduler = ManualScheduler()
    private let processes = FakeProcessSource()
    private let devices = FakeDeviceSource()
    private let permission = FakePermission(.authorized)
    private let defaults = MemoryDefaults()
    private var brokenDevices: Set<String> = []
    private var routes: [FakeRoute] = []
    private var services: AppServices!

    private var routing: RoutingManager { services.routing }
    private var live: [FakeRoute] { routes.filter { !$0.isStopped } }
    private var store: AppPreferenceStore { AppPreferenceStore(defaults: defaults) }
    private let bass = EqualizerSettings(.bass)

    override func setUp() async throws {
        devices.list = [.speakers, .headphones]
        devices.defaultUID = "speakers"
        processes.add(100, pid: 1, app: "music", playing: true)
    }

    private func launch() {
        routes = []
        services = AppServices(
            processStore: AudioProcessStore(source: processes, scheduler: scheduler),
            systemAudio: SystemAudioController(source: devices, alert: FakeAlertVolume(), scheduler: scheduler, store: store),
            microphone: MicrophoneController(source: FakeInputSource(), scheduler: scheduler, store: store),
            routing: RoutingManager(store: store, permission: permission, scheduler: scheduler, repairsTaps: true) { [unowned self] process, device, source, gain, _ in
                if let device, brokenDevices.contains(device.uid) { throw CoreAudioError.unsupportedFormat("test") }
                let route = FakeRoute(process: process, device: device, source: source, gain: gain)
                routes.append(route)
                return route
            },
            profileStore: store, scheduler: scheduler)
        services.start()
    }

    private func setPlaying(_ playing: Bool) {
        processes.entries[100]?.playing = playing
        processes.activity.fire()
        scheduler.advance(by: 0.1)
    }

    // MARK: Settings

    func testMovingABandTurnsItOnAndFindsPresets() {
        var equalizer = EqualizerSettings()
        XCTAssertEqual(equalizer.preset, .flat)
        XCTAssertFalse(equalizer.isActive)
        for (band, gain) in EqualizerPreset.bass.gains.enumerated() { equalizer.setGain(gain, band: band) }
        XCTAssertEqual(equalizer, bass)
        XCTAssertEqual(equalizer.preset, .bass)
        equalizer.setGain(99, band: 0)
        equalizer.setGain(.nan, band: 1)
        equalizer.setGain(3, band: 10)
        XCTAssertEqual(equalizer.gains.prefix(2), [12, 0])
        XCTAssertNil(equalizer.preset)
        equalizer.isEnabled = false
        XCTAssertFalse(equalizer.isActive)
        XCTAssertEqual(equalizer.activeGains, EqualizerSettings.flat)
        XCTAssertFalse(EqualizerSettings(.flat).isActive)
    }

    func testSavedPreferencesFromBeforeAndNonsenseAreRead() throws {
        func read(_ json: String) throws -> AppPreference { try JSONDecoder().decode(AppPreference.self, from: Data(json.utf8)) }
        XCTAssertEqual(try read(#"{"deviceUID":"headphones","volume":0.5}"#), AppPreference(deviceUID: "headphones", volume: 0.5))
        XCTAssertEqual(try read(#"{"equalizer":{"isEnabled":true,"gains":[1,2]}}"#).equalizer, EqualizerSettings(isEnabled: true))
        XCTAssertEqual(try read(#"{"equalizer":{"isEnabled":true,"gains":[90,0,0,0,0,0,0,0,0,-90]}}"#).equalizer.gains, [12, 0, 0, 0, 0, 0, 0, 0, 0, -12])
        XCTAssertEqual(try read(#"{"equalizer":{}}"#).equalizer, EqualizerSettings())
    }

    func testSliderSteps() {
        XCTAssertEqual(BandSlider.gain(at: 0), 12)
        XCTAssertEqual(BandSlider.gain(at: 0.5), 0)
        XCTAssertEqual(BandSlider.gain(at: 2), -12)
        XCTAssertEqual(BandSlider.gain(at: 0.26), 6)
        var steps = ScrollSteps()
        XCTAssertEqual([1, 2, 3, -8].map { steps.add($0, precise: true) }, [0, 0, 1, -1])
        XCTAssertEqual(steps.add(-0.1, precise: false), -1)
    }

    func testTakingTheKnobDoesNotMoveIt() {
        let height: CGFloat = 116
        for gain in stride(from: Float(-12), through: 12, by: 0.5) {
            let center = BandSlider.knobCenter(for: gain, height: height)
            for press in stride(from: center - 5, through: center + 5, by: 1) {
                let offset = BandSlider.grabOffset(at: press, gain: gain, height: height)
                XCTAssertEqual(BandSlider.gain(at: press - offset, height: height), gain)
                // From there it follows the pointer: 105 points for 24 dB.
                XCTAssertEqual(BandSlider.gain(at: press + 17.5 - offset, height: height), max(-12, gain - 4))
            }
        }
        // Away from the knob, the track takes it to the pointer.
        let offset = BandSlider.grabOffset(at: 23, gain: 0, height: height)
        XCTAssertEqual(offset, 0)
        XCTAssertEqual(BandSlider.gain(at: 23 - offset, height: height), 8)
    }

    // MARK: Routes

    func testOnlyAnEqualizerThatDoesSomethingNeedsARoute() {
        launch()
        routing.setEqualizer(EqualizerSettings(.flat), for: "music")
        XCTAssertTrue(routes.isEmpty)
        routing.setEqualizer(EqualizerSettings(isEnabled: false, gains: bass.gains), for: "music")
        XCTAssertTrue(routes.isEmpty)
        routing.setEqualizer(bass, for: "music")
        XCTAssertEqual(live.map(\.device), [.speakers])
        XCTAssertEqual(live[0].gain, 1)
        XCTAssertEqual(live[0].equalizerGains, bass.gains)
        XCTAssertTrue(live[0].isRunning)
        XCTAssertEqual(routing.states["music"], .active(deviceUID: "speakers"))
    }

    func testTurningItOffStopsTheFiltersAtOnceAndTheRouteAtThePause() {
        launch()
        routing.setEqualizer(bass, for: "music")
        var off = bass
        off.isEnabled = false
        for flat in [off, EqualizerSettings(.flat), EqualizerSettings()] {
            routing.setEqualizer(bass, for: "music")
            routing.setEqualizer(flat, for: "music")
            XCTAssertEqual(live.count, 1, "letting go of it in the middle of a sound would be heard")
            XCTAssertEqual(live[0].equalizerGains, EqualizerSettings.flat)
            XCTAssertEqual(live[0].gain, 1)
        }
        XCTAssertEqual(routes.count, 1)
        setPlaying(false)
        XCTAssertTrue(live.isEmpty)
        setPlaying(true)
        XCTAssertEqual(routes.count, 1, "macOS plays it by itself again")
        XCTAssertNil(routing.preferences["music"])
    }

    /// The same while it's on the system's output because its own device isn't connected.
    func testTurningItOffWithItsDeviceMissingAlsoWaitsForThePause() {
        let missing = AppPreference(deviceUID: "headphones", deviceName: "Headphones", equalizer: bass)
        devices.list = [.speakers]
        store.save(["music": missing])
        launch()
        scheduler.advance(by: RoutingManager.reconnectGrace + 0.5)
        XCTAssertEqual(live.map(\.device), [.speakers])
        let made = routes.count
        var passingZero = EqualizerSettings()
        passingZero.setGain(0, band: 0)
        for flat in [EqualizerSettings(isEnabled: false, gains: bass.gains), EqualizerSettings(.flat), passingZero] {
            routing.setEqualizer(bass, for: "music")
            routing.setEqualizer(flat, for: "music")
            XCTAssertEqual(live.count, 1, "letting go of it in the middle of a sound would be heard")
            XCTAssertEqual(live.first?.equalizerGains, EqualizerSettings.flat)
            XCTAssertEqual(live.first?.gain, 1)
            XCTAssertEqual(routing.states["music"], .deviceMissing(name: "Headphones", substitute: .systemDefault))
        }
        // Its volume goes through the same place.
        routing.setVolume(0.5, for: "music")
        routing.setVolume(1, for: "music")
        XCTAssertEqual(live.map(\.gain), [1])
        XCTAssertEqual(routes.count, made, "always the same route")
        setPlaying(false)
        XCTAssertTrue(live.isEmpty)
        setPlaying(true)
        XCTAssertEqual(routes.count, made, "macOS plays it by itself again")
        // Back with its device, it goes there.
        devices.list = [.speakers, .headphones]
        devices.deviceChanges.fire()
        scheduler.advance(by: 5)
        XCTAssertEqual(live.map(\.device), [.headphones])
    }

    func testChangingBandsKeepsTheRouteAndTheRest() {
        launch()
        routing.setDevice(.headphones, for: "music")
        routing.setVolume(0.4, for: "music")
        for gain in stride(from: Float(0.5), through: 12, by: 0.5) {
            var equalizer = routing.preference(for: "music").equalizer
            equalizer.setGain(gain, band: 3)
            routing.setEqualizer(equalizer, for: "music")
        }
        XCTAssertEqual(routes.count, 1)
        XCTAssertEqual(live[0].equalizerGains[3], 12)
        XCTAssertEqual(live[0].gain, 0.4)
        routing.setVolume(1, for: "music")
        routing.setDevice(nil, for: "music")
        XCTAssertEqual(live.map(\.device), [.speakers])
        XCTAssertEqual(live[0].equalizerGains[3], 12, "it goes with the app, not with the device")
    }

    func testItSurvivesARestartPerApp() {
        processes.add(200, pid: 2, app: "chat", playing: true)
        launch()
        routing.setEqualizer(bass, for: "music")
        var off = EqualizerSettings(isEnabled: false, gains: [1, -2, 3, -4, 5, -6, 7, -8, 9, -10])
        routing.setEqualizer(off, for: "chat")
        routing.shutDown()
        launch()
        XCTAssertEqual(routing.preference(for: "music").equalizer, bass)
        XCTAssertEqual(routing.preference(for: "chat").equalizer, off)
        XCTAssertEqual(live.map(\.process.id), ["music"])
        XCTAssertEqual(live[0].equalizerGains, bass.gains)
        off.isEnabled = true
        routing.setEqualizer(off, for: "chat")
        XCTAssertEqual(live.first { $0.process.id == "chat" }?.equalizerGains, off.gains)
        routing.forget("music")
        XCTAssertEqual(store.load()["music"], nil)
    }

    func testItStaysOnTheFallbackAndAfterSleep() {
        store.save(["music": AppPreference(deviceUID: "headphones", deviceName: "Headphones", equalizer: bass)])
        launch()
        devices.list = [.speakers]
        devices.deviceChanges.fire()
        scheduler.advance(by: RoutingManager.reconnectGrace + 0.5)
        XCTAssertEqual(live.map(\.device), [.speakers])
        XCTAssertEqual(live[0].equalizerGains, bass.gains)
        services.willSleep()
        services.didWake()
        XCTAssertEqual(live.count, 1)
        XCTAssertEqual(live[0].equalizerGains, bass.gains, "a route made again has it too")
    }

    func testADeviceThatDoesNotWorkIsReplacedWithTheEqualizer() {
        store.save(["music": AppPreference(deviceUID: "headphones", equalizer: bass)])
        brokenDevices = ["headphones"]
        launch()
        XCTAssertEqual(live.map(\.device), [.speakers])
        XCTAssertEqual(live[0].equalizerGains, bass.gains)
        // With nowhere left to equalize it, it's better heard as it is than not at all.
        brokenDevices = ["headphones", "speakers"]
        launch()
        XCTAssertTrue(live.isEmpty)
        guard case .failed = routing.states["music"] else { return XCTFail("it has to say so") }
    }

    /// The speakers here have no volume of their own, so it's up to AudioRouter.
    func testItAddsUpWithADeviceTurnedDown() {
        launch()
        XCTAssertTrue(services.systemAudio.devices.contains(.speakers))
        services.systemAudio.setVolume(0.5, for: .speakers)
        XCTAssertEqual(live.map(\.gain), [0.25])
        XCTAssertEqual(live[0].equalizerGains, EqualizerSettings.flat)
        routing.setEqualizer(bass, for: "music")
        XCTAssertEqual(live.map(\.gain), [0.25])
        XCTAssertEqual(live[0].equalizerGains, bass.gains)
        routing.setEqualizer(EqualizerSettings(), for: "music")
        XCTAssertEqual(live.map(\.gain), [0.25], "the device is still turned down")
        XCTAssertEqual(live[0].equalizerGains, EqualizerSettings.flat)
        XCTAssertEqual(routes.count, 1)
    }

    func testAnAppThatPickedItsOutputStaysThere() {
        processes.entries[100]?.outputs = [OutputDevice.headphones.objectID]
        launch()
        routing.setEqualizer(bass, for: "music")
        XCTAssertEqual(live.map(\.device), [.headphones])
        XCTAssertEqual(live[0].equalizerGains, bass.gains)
    }

    func testMutedAppStaysMuted() {
        launch()
        routing.setEqualizer(bass, for: "music")
        routing.toggleMute(for: "music")
        XCTAssertEqual(live.map(\.gain), [0])
        routing.toggleMute(for: "music")
        XCTAssertEqual(live[0].equalizerGains, bass.gains)
    }

    func testFirstUseAsksForPermission() {
        permission.status = .notDetermined
        launch()
        routing.setEqualizer(EqualizerSettings(.flat), for: "music")
        XCTAssertEqual(permission.requests, 0)
        routing.setEqualizer(bass, for: "music")
        XCTAssertEqual(permission.requests, 1)
        XCTAssertEqual(live.count, 1)
    }

    /// On with every band at 0 dB sounds the same as off, so there's nothing to remember.
    func testOnButFlatIsNotAChange() {
        launch()
        routing.setEqualizer(EqualizerSettings(.flat), for: "music")
        XCTAssertNil(routing.preferences["music"])
        XCTAssertNil(store.load()["music"])
        // The bands kept while it's off are.
        routing.setEqualizer(EqualizerSettings(isEnabled: false, gains: bass.gains), for: "music")
        XCTAssertNotNil(store.load()["music"])
        routing.setEqualizer(EqualizerSettings(), for: "music")

        let entry = AppEntry(id: "music", name: "music", bundleURL: nil, isPlaying: true)
        routing.setVolume(0.5, for: "music")
        services.profiles.saveCurrent(as: "Quiet", apps: [entry])
        routing.setEqualizer(EqualizerSettings(.flat), for: "music")
        XCTAssertEqual(services.profiles.active?.name, "Quiet")
        routing.setEqualizer(bass, for: "music")
        XCTAssertNil(services.profiles.active)
        services.profiles.saveCurrent(as: "Bass", apps: [entry])
        routing.setEqualizer(EqualizerSettings(isEnabled: false, gains: bass.gains), for: "music")
        XCTAssertNil(services.profiles.active, "on or off matters once there are bands")
    }

    func testProfilesBringItBack() {
        launch()
        routing.setEqualizer(bass, for: "music")
        let entry = AppEntry(id: "music", name: "music", bundleURL: nil, isPlaying: true)
        services.profiles.saveCurrent(as: "Bass", apps: [entry])
        XCTAssertEqual(services.profiles.active?.name, "Bass")
        routing.setEqualizer(EqualizerSettings(), for: "music")
        XCTAssertNil(services.profiles.active)
        services.profiles.apply(services.profiles.profiles[0].id)
        XCTAssertEqual(live[0].equalizerGains, bass.gains)
        XCTAssertEqual(services.profiles.active?.name, "Bass")
    }
}
