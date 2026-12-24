import CoreAudio
import XCTest

/// An app, its taps and its device, simulated sample by sample through the real renderer. Small
/// buffers at a low rate, or minutes of sound would take too long.
@MainActor
private final class SimulatedAudio {
    static let rate = 3000.0
    static let frames = 32
    static let step = Double(frames) / rate

    let scheduler = ManualScheduler()
    private(set) var time = 0.0
    private(set) var routes: [SimulatedRoute] = []
    var live: [SimulatedRoute] { routes.filter { !$0.isStopped } }
    /// What the app plays at each moment.
    var sound: (Double) -> Float = SimulatedAudio.tone
    var frozen: Range<Double>?
    /// macOS starts the device when the tap gets audio. It doesn't say whether silence counts.
    var silenceStartsTheDevice = true
    /// Taps that will be broken from birth, or from the moment the app thaws.
    var bornBroken = 0
    var thawingBreaksTaps = false
    var creationFails = false

    nonisolated static func tone(_ time: Double) -> Float { Float(sin(time * 2 * .pi * 440)) * 0.3 }

    func makeRoute(_ process: AudioProcess, _ device: OutputDevice?, _ gain: Float) throws -> SimulatedRoute {
        if creationFails { throw CoreAudioError.osStatus("test", -50) }
        let route = SimulatedRoute(self, device, gain)
        if bornBroken > 0 { (bornBroken, route.tap) = (bornBroken - 1, .silent) }
        routes.append(route)
        return route
    }

    func step() {
        for route in live { route.render() }
        time += Self.step
        if thawingBreaksTaps, let frozen, time >= frozen.upperBound, time - Self.step < frozen.upperBound { live.forEach { $0.tap = .silent } }
        scheduler.advance(by: Self.step)
    }

    func freeze(for duration: Double) { frozen = time..<time + duration }
    func isFrozen(at time: Double) -> Bool { frozen?.contains(time) ?? false }
}

@MainActor
private final class SimulatedRoute: AppRoute {
    enum Tap { case good, silent, residue }

    private unowned let audio: SimulatedAudio
    private let renderer: AudioRenderer
    let device: OutputDevice?
    let created: Double
    var tap = Tap.good
    var isDeviceStuck = false
    /// The loudest it played in the last buffer.
    private(set) var output: Float = 0
    private(set) var isRunning = false
    private(set) var isStopped = false
    private var hasStarted = false

    init(_ audio: SimulatedAudio, _ device: OutputDevice?, _ gain: Float) {
        self.audio = audio
        self.device = device
        created = audio.time
        renderer = AudioRenderer(layout: TapLayout(firstBuffer: 0, bufferCount: 1, channelCount: 2), stereoPair: .standard, sampleRate: SimulatedAudio.rate, gain: gain)
    }

    var gain: Float { get { renderer.gain.float } set { renderer.gain.float = newValue } }
    var level: Float { isRunning ? renderer.level.float : 0 }
    var callbackCount: UInt32 { renderer.callbacks.count }
    var cutCount: UInt32 { renderer.cuts.count }
    var isSilent: Bool { renderer.isSilent }
    var hasSounded: Bool { renderer.hasSounded }
    func start() { (isRunning, hasStarted) = (true, false) }
    func suspend() { (isRunning, output) = (false, 0) }
    func stop() { suspend(); isStopped = true }

    func render() {
        output = 0
        guard isRunning, !isDeviceStuck, device != nil else { return }
        var input = [Float](repeating: 0, count: 2 * SimulatedAudio.frames), result = input
        for frame in 0..<SimulatedAudio.frames {
            let time = audio.time + Double(frame) / SimulatedAudio.rate
            guard !audio.isFrozen(at: time) else { continue }
            let sample = audio.sound(time)
            let delivered = switch tap { case .good: sample; case .silent: Float(0); case .residue: sample * 1e-8 }
            (input[2 * frame], input[2 * frame + 1]) = (delivered, delivered)
        }
        if !hasStarted {
            guard audio.silenceStartsTheDevice ? !audio.isFrozen(at: audio.time) : input.contains(where: { $0 != 0 }) else { return }
            hasStarted = true
        }
        let size = UInt32(input.count * MemoryLayout<Float>.size)
        input.withUnsafeMutableBytes { input in
            result.withUnsafeMutableBytes { result in
                let source = AudioBufferList.allocate(maximumBuffers: 1), target = AudioBufferList.allocate(maximumBuffers: 1)
                defer { free(source.unsafeMutablePointer); free(target.unsafeMutablePointer) }
                source[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: size, mData: input.baseAddress)
                target[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: size, mData: result.baseAddress)
                renderer.render(input: source, output: target)
            }
        }
        output = result.map(abs).max() ?? 0
    }
}

/// On macOS 26 a tap can lose its place when the app freezes, and then it delivers silence for as
/// long as the route lasts. Making it again must never cost more than it repairs.
@MainActor
final class BrokenTapTests: XCTestCase {
    private var audio = SimulatedAudio()
    private var routing: RoutingManager!

    private func launch(_ preference: AppPreference = AppPreference(deviceUID: "headphones"), repairsTaps: Bool = true,
                        _ prepare: (SimulatedAudio) -> Void = { _ in }) {
        audio = SimulatedAudio()
        prepare(audio)
        let store = AppPreferenceStore(defaults: MemoryDefaults())
        store.save(["music": preference])
        routing = RoutingManager(store: store, permission: FakePermission(.authorized), scheduler: audio.scheduler, repairsTaps: repairsTaps) { [audio] process, device, _, gain in
            try audio.makeRoute(process, device, gain)
        }
        routing.update(devices: [.speakers, .headphones], defaultDeviceUID: "speakers")
        setPlaying(true)
        run(5.3)
        XCTAssertEqual(audio.routes.count, 1)
    }

    private func setPlaying(_ playing: Bool, processes: [AudioObjectID] = [100]) {
        routing.update(processes: [AudioProcess(id: "music", objectIDs: processes, pids: [1], name: "music", bundleID: "music", bundleURL: nil, isRunningAudio: playing, kind: .app)])
    }

    private struct Heard {
        /// How long macOS had the app to itself: on the default output, at full volume.
        var released = 0.0
        /// How long there was sound on the chosen device, and when it first came.
        var sound = 0.0
        var firstSound: Double?
        var peak: Float = 0
        var failed = 0.0
        var waiting = 0.0
        /// The longest the panel said that it was playing, with nothing to be heard.
        var falselyActive = 0.0
        var mostRoutes = 0
        var state: RouteState?
    }

    @discardableResult
    private func run(_ duration: Double) -> Heard {
        var heard = Heard(), silentWhileActive = 0.0
        let start = audio.time
        while audio.time < start + duration {
            audio.step()
            let output = audio.live.map(\.output).max() ?? 0
            if audio.live.isEmpty { heard.released += SimulatedAudio.step }
            if output > 0.001 {
                heard.sound += SimulatedAudio.step
                heard.firstSound = heard.firstSound ?? audio.time - start
            }
            switch routing.states["music"] {
            case .failed: heard.failed += SimulatedAudio.step
            case .waitingForSound: heard.waiting += SimulatedAudio.step
            default: break
            }
            if case .active = routing.states["music"], output == 0 { silentWhileActive += SimulatedAudio.step } else { silentWhileActive = 0 }
            heard.falselyActive = max(heard.falselyActive, silentWhileActive)
            heard.peak = max(heard.peak, output)
            heard.mostRoutes = max(heard.mostRoutes, audio.live.count)
        }
        heard.state = routing.states["music"]
        return heard
    }

    private let active = RouteState.active(deviceUID: "headphones")

    // MARK: Freezes

    /// At 100%, giving up on the route plays the app on the default output, so it can't be the
    /// price of a repair. Not even if the app takes longer to come back than a device to answer.
    func testLongFreezesNeverLetGoOfTheApp() {
        for volume: Float in [1, 0.5] {
            for (silenceStarts, breaks) in [(true, false), (true, true), (false, false), (false, true)] {
                for duration in volume == 1 ? [0.1, 0.4, 0.8, 3, 6, 12, 75] : [0.1, 3, 12] {
                    let name = "\(duration) s at \(volume), silence starts the device: \(silenceStarts), thawing breaks the tap: \(breaks)"
                    launch(AppPreference(deviceUID: "headphones", volume: volume)) { ($0.silenceStartsTheDevice, $0.thawingBreaksTaps) = (silenceStarts, breaks) }
                    audio.freeze(for: duration)
                    let frozen = run(duration), after = run(32)
                    for heard in [frozen, after] {
                        XCTAssertEqual(heard.released, 0, name)
                        XCTAssertEqual(heard.failed, 0, name)
                        XCTAssertLessThan(heard.falselyActive, 3, name)
                        XCTAssertEqual(heard.mostRoutes, 1, name)
                        XCTAssertLessThan(heard.peak, 0.3 * volume + 0.001, name)
                    }
                    XCTAssertLessThan(after.firstSound ?? .infinity, breaks ? 31 : 0.1, name)
                    let end = run(2)
                    XCTAssertEqual(end.sound, 2, accuracy: 0.02, name)
                    XCTAssertEqual(end.state, active, name)
                    routing.shutDown()
                }
            }
        }
    }

    func testNewTapThatIsBrokenTooIsMadeAgain() {
        launch()
        audio.live[0].tap = .silent
        audio.bornBroken = .max
        let broken = audio.time
        var heard = run(120)
        let times = audio.routes.dropFirst().map { $0.created - broken }
        XCTAssertLessThan(times[0], 1.6)
        XCTAssertEqual(zip(times.dropFirst(), times).map { ($0 - $1).rounded() }, [5, 30, 30, 30])
        XCTAssertLessThan(heard.falselyActive, 3)
        XCTAssertGreaterThan(heard.waiting, 116)
        XCTAssertEqual(heard.state, .waitingForSound)
        XCTAssertEqual(heard.released, 0)

        audio.bornBroken = 0
        heard = run(33)
        XCTAssertEqual(heard.released, 0)
        XCTAssertEqual(heard.state, active)
        // And the next time it's quick again.
        audio.live[0].tap = .silent
        run(2)
        XCTAssertGreaterThan(run(1).sound, 0.98)
    }

    /// The new tap gives half a second of sound and stops.
    func testRepairThatDoesNotLastIsNotTakenForActive() {
        launch()
        audio.live[0].tap = .silent
        let count = audio.routes.count
        while audio.routes.count == count { audio.step() }
        run(0.5)
        audio.live[0].tap = .silent
        run(2)
        XCTAssertEqual(routing.states["music"], .waitingForSound)
        run(5)
        XCTAssertEqual(routing.states["music"], active)
        XCTAssertGreaterThan(run(1).sound, 0.98)
    }

    func testTapThatLeavesAResidueIsMadeAgain() {
        launch()
        audio.live[0].tap = .residue
        run(3)
        XCTAssertEqual(audio.routes.count, 2)
        XCTAssertGreaterThan(run(1).sound, 0.98)

        // Nor is it a sound if it's reached little by little.
        let start = audio.time
        audio.sound = { SimulatedAudio.tone($0) * Float(exp(-5 * min($0 - start, 4))) }
        run(15)
        XCTAssertEqual(audio.routes.count, 3)
    }

    // MARK: Silence

    /// Many players keep playing silence for a while after pausing.
    func testQuietAppIsNeitherReleasedNorCutWhenItSoundsAgain() {
        for silenceStarts in [true, false] {
            for (quiet, times) in [(15.0, 4), (300, 1)] {
                let name = "\(quiet) s, silence starts the device: \(silenceStarts)"
                launch { $0.silenceStartsTheDevice = silenceStarts }
                for _ in 0..<times {
                    let start = audio.time
                    audio.sound = { $0 >= start && $0 < start + quiet ? 0 : SimulatedAudio.tone($0) }
                    let silent = run(quiet), after = run(20)
                    XCTAssertEqual(silent.released + after.released, 0, name)
                    XCTAssertEqual(silent.failed + after.failed, 0, name)
                    XCTAssertEqual(silent.sound, 0, accuracy: 0.02, name)
                    XCTAssertLessThan(silent.falselyActive, 3, name)
                    XCTAssertLessThan(after.firstSound ?? .infinity, 0.03, name)
                    XCTAssertEqual(after.sound, 20, accuracy: 0.03, name)
                    XCTAssertEqual(after.state, active, name)
                }
                XCTAssertLessThan(audio.routes.count, 14, name)
                routing.shutDown()
            }
        }
    }

    func testPausedAppIsNotWaitedFor() {
        launch()
        audio.live[0].tap = .silent
        audio.bornBroken = .max
        run(10)
        XCTAssertEqual(routing.states["music"], .waitingForSound)
        setPlaying(false)
        XCTAssertEqual(routing.states["music"], active)
        let count = audio.routes.count
        run(100)
        XCTAssertEqual(audio.routes.count, count)
        audio.bornBroken = 0
        setPlaying(true)
        XCTAssertEqual(run(3).released, 0)
        XCTAssertGreaterThan(run(1).sound, 0.98)
    }

    /// A new process of the app rebuilds the route. It's still the same repair.
    func testRebuildingTheRouteDoesNotForgetThatItIsMute() {
        launch { $0.silenceStartsTheDevice = false }
        audio.live[0].tap = .silent
        audio.bornBroken = 3
        run(4)
        setPlaying(true, processes: [100, 101])
        XCTAssertEqual(routing.states["music"], .waitingForSound)
        let heard = run(40)
        XCTAssertEqual(heard.released + heard.failed, 0)
        XCTAssertEqual(heard.state, active)
    }

    // MARK: When it can't be made again

    func testRepairThatFailsForAMomentKeepsTheAppRouted() {
        launch()
        audio.live[0].tap = .silent
        audio.creationFails = true
        let heard = run(20)
        XCTAssertEqual(heard.released, 0)
        guard case .failed = heard.state else { return XCTFail("\(String(describing: heard.state))") }
        audio.creationFails = false
        XCTAssertEqual(run(31).released, 0)
        XCTAssertEqual(run(1).state, active)
        XCTAssertGreaterThan(run(1).sound, 0.98)
    }

    /// If it never works, the app isn't left mute: it's the same as with any other broken device.
    func testRepairThatNeverWorksGivesTheAppBackInTheEnd() {
        launch()
        audio.live[0].tap = .silent
        audio.creationFails = true
        XCTAssertEqual(run(50).released, 0)
        run(10)
        XCTAssertTrue(audio.live.isEmpty)
        guard case .failed = routing.states["music"] else { return XCTFail("\(routing.states)") }
    }

    func testDeviceThatStopsAfterARepairIsStillNoticed() {
        launch()
        audio.live[0].tap = .silent
        run(20)
        XCTAssertEqual(audio.routes.count, 2)
        audio.live[0].isDeviceStuck = true
        run(2 * RoutingManager.stallCheckInterval)
        XCTAssertTrue(audio.live.isEmpty || audio.routes.count > 2, "\(routing.states)")
    }

    // MARK: Starting over

    func testChoosingTheDeviceOrWakingDoesNotWaitForTheNextAttempt() {
        for startOver in [{ $0.setDevice(.headphones, for: "music") }, { $0.retry("music") }, { $0.systemWillSleep(); $0.systemDidWake() }] as [@MainActor (RoutingManager) -> Void] {
            launch()
            audio.live[0].tap = .silent
            audio.bornBroken = 2
            run(10)
            XCTAssertEqual(audio.routes.count, 3)
            XCTAssertEqual(routing.states["music"], .waitingForSound)
            startOver(routing)
            run(1.1)
            XCTAssertGreaterThan(run(1).sound, 0.98)
            run(1)
            XCTAssertEqual(routing.states["music"], active)
            // What came before says nothing about the next time either.
            audio.live[0].tap = .silent
            run(2)
            XCTAssertGreaterThan(run(1).sound, 0.98)
            routing.shutDown()
        }
    }

    // MARK: Before macOS 26

    func testTapsThatRecoverByThemselvesAreLeftAlone() {
        XCTAssertEqual(RoutingManager.tapsLoseTheirPlace, ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26)
        launch(repairsTaps: false)
        for duration in [0.1, 1, 6, 75] {
            audio.freeze(for: duration)
            XCTAssertEqual(run(duration + 5).released, 0)
            XCTAssertGreaterThan(run(1).sound, 0.98)
        }
        XCTAssertEqual(audio.routes.count, 1)
    }
}
