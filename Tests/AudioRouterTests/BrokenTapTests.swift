import CoreAudio
import XCTest

/// An app, its taps and its device, simulated sample by sample through the real renderer. Small
/// buffers at a low rate, or minutes of sound would take too long.
@MainActor
private final class SimulatedAudio {
    static var rate = 3000.0
    static var frames = 32
    static var step: Double { Double(frames) / rate }

    let scheduler = ManualScheduler()
    private(set) var time = 0.0
    private(set) var routes: [SimulatedRoute] = []
    var live: [SimulatedRoute] { routes.filter { !$0.isStopped } }
    /// What the app plays at each moment.
    var sound: (Double) -> Float = SimulatedAudio.tone
    var frozen: Range<Double>?
    /// macOS starts the device when the tap gets audio, unless it's told to start at once. It
    /// doesn't say whether silence counts.
    var silenceStartsTheDevice = true
    var startingAtOnceWorks = true
    /// Listed, but never asks for audio.
    var brokenDevices: Set<String> = []
    /// Taps that will be broken from birth, or from the moment the app thaws.
    var bornBroken = 0
    var thawingBreaksTaps = false
    /// How many of the next times that a device starts again its tap will be broken.
    var resumesBroken = 0
    /// How long a device takes to ask for audio once it's started.
    var startDelay = 0.0
    var creationFails = false
    var failingDevice: String?

    nonisolated static func tone(_ time: Double) -> Float { Float(sin(time * 2 * .pi * 440)) * 0.3 }

    /// In one buffer out of eight: it takes longer to find than the first check for holes in all of them.
    static func isInSomeHole(_ time: Double, _ frame: Int) -> Bool {
        Int((time / step).rounded()) % 8 == 0 && frame >= frames - 16
    }

    func makeRoute(_ process: AudioProcess, _ device: OutputDevice?, _ gain: Float, _ startsAtOnce: Bool) throws -> SimulatedRoute {
        if creationFails || (failingDevice != nil && device?.uid == failingDevice) { throw CoreAudioError.osStatus("test", -50) }
        let route = SimulatedRoute(self, device, gain, startsAtOnce: startsAtOnce && startingAtOnceWorks)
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
    enum Tap { case good, silent, residue, pieces, holes, someHoles }

    private unowned let audio: SimulatedAudio
    private let renderer: AudioRenderer
    let device: OutputDevice?
    let created: Double
    var tap = Tap.good
    private let startsAtOnce: Bool
    /// The loudest it played in the last buffer.
    private(set) var output: Float = 0
    private(set) var isRunning = false
    private(set) var isStopped = false
    private var hasStarted = false

    init(_ audio: SimulatedAudio, _ device: OutputDevice?, _ gain: Float, startsAtOnce: Bool) {
        self.startsAtOnce = startsAtOnce
        self.audio = audio
        self.device = device
        created = audio.time
        renderer = AudioRenderer(layout: TapLayout(firstBuffer: 0, bufferCount: 1, channelCount: 2), stereoPair: .standard, sampleRate: SimulatedAudio.rate, gain: gain)
    }

    var gain: Float { get { renderer.gain.float } set { renderer.gain.float = newValue } }
    var equalizerGains: [Float] { get { renderer.equalizer.gains } set { renderer.equalizer.gains = newValue } }
    var level: Float { isRunning ? renderer.level.float : 0 }
    var callbackCount: UInt32 { renderer.callbacks.count }
    var cutCount: UInt32 { renderer.cuts.count }
    var isSilent: Bool { renderer.isSilent }
    var holeCheckCount: UInt32 { renderer.holeChecks.count }
    var scatteredHoleCount: UInt32 { renderer.scatteredHoles.count }
    var soundCount: UInt32 { renderer.soundCount }
    private var starts = 0
    private var startedAt = 0.0
    func start() {
        if starts > 0, audio.resumesBroken > 0 { (audio.resumesBroken, tap) = (audio.resumesBroken - 1, .silent) }
        (isRunning, hasStarted, startedAt, starts) = (true, false, audio.time, starts + 1)
    }
    func suspend() { (isRunning, output) = (false, 0) }
    func stop() { suspend(); isStopped = true }

    func render() {
        output = 0
        guard isRunning, let device, !audio.brokenDevices.contains(device.uid), audio.time >= startedAt + audio.startDelay else { return }
        var input = [Float](repeating: 0, count: 2 * SimulatedAudio.frames), result = input
        for frame in 0..<SimulatedAudio.frames {
            let time = audio.time + Double(frame) / SimulatedAudio.rate
            guard !audio.isFrozen(at: time) else { continue }
            let sample = audio.sound(time)
            let delivered = switch tap { case .good: sample; case .silent: Float(0); case .residue: sample * 1e-8; case .pieces: Int(time * 10).isMultiple(of: 2) ? sample : 0
            case .holes: frame < SimulatedAudio.frames - 6 ? sample : sample * 0.01
            case .someHoles: SimulatedAudio.isInSomeHole(audio.time, frame) ? sample * 0.01 : sample }
            (input[2 * frame], input[2 * frame + 1]) = (delivered, delivered)
        }
        if !hasStarted {
            guard startsAtOnce || (audio.silenceStartsTheDevice ? !audio.isFrozen(at: audio.time) : input.contains(where: { $0 != 0 })) else { return }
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

    private func launch(_ preference: AppPreference = AppPreference(deviceUID: "headphones"), fallback: FallbackOutput = .systemDefault, repairsTaps: Bool = true,
                        _ prepare: (SimulatedAudio) -> Void = { _ in }) {
        audio = SimulatedAudio()
        prepare(audio)
        let store = AppPreferenceStore(defaults: MemoryDefaults())
        store.save(["music": preference])
        store.saveFallback(fallback)
        routing = RoutingManager(store: store, permission: FakePermission(.authorized), scheduler: audio.scheduler, repairsTaps: repairsTaps) { [audio] process, device, _, gain, startsAtOnce in
            try audio.makeRoute(process, device, gain, startsAtOnce)
        }
        routing.update(devices: [.speakers, .headphones, .monitor], defaultDeviceUID: "speakers")
        setPlaying(true)
        run(5.3)
        XCTAssertEqual(audio.routes.count, 1)
    }

    private func setPlaying(_ playing: Bool, processes: [AudioObjectID] = [100]) {
        routing.update(processes: [AudioProcess(id: "music", objectIDs: processes, pids: [1], name: "music", bundleURL: nil, isRunningAudio: playing, kind: .app)])
    }

    private struct Heard {
        /// How long macOS had the app to itself: on the default output, at full volume.
        var released = 0.0
        /// Time released or playing through an explicit route to the default speakers.
        var leaked = 0.0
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
            if audio.live.isEmpty || audio.live.contains(where: { $0.device?.uid == "speakers" && $0.output > 0.001 }) {
                heard.leaked += SimulatedAudio.step
            }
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
                    // Up to the next attempt: 5 s after the first, then 10 twice, and then 30.
                    let limit = duration < 5 ? 6.0 : duration < 25 ? 11 : 31
                    XCTAssertLessThan(after.firstSound ?? .infinity, breaks ? limit : 0.1, name)
                    let end = run(2)
                    XCTAssertEqual(end.sound, 2, accuracy: 0.02, name)
                    XCTAssertEqual(end.state, active, name)
                    routing.shutDown()
                }
            }
        }
    }

    /// Every moment a freeze can start at between two looks, in steps of half a buffer. The buffer
    /// that ends in the cut still has sound in it, so a look right after it finds both.
    private var momentsBetweenLooks: [Double] {
        (0..<Int(2 * RoutingManager.tapCheckInterval / SimulatedAudio.step) + 2).map { Double($0) * SimulatedAudio.step / 2 }
    }

    /// In real audio, one freeze of 0.1 s left an app mute until it was a suspicious silence.
    func testTapThatBreaksIsMadeAgainSoonWheneverItHappens() {
        for moment in momentsBetweenLooks {
            launch()
            let start = audio.time + moment
            audio.frozen = start..<start + 0.1
            run(moment + 0.05)
            XCTAssertEqual(audio.live[0].cutCount, 1, "\(moment) s")
            audio.live[0].tap = .silent // Before the app thaws, so there's no other cut.
            let heard = run(3)
            XCTAssertEqual(audio.routes.count, 2, "\(moment) s")
            // A look finds it after half a second of silence.
            XCTAssertLessThan(heard.firstSound ?? .infinity, RoutingManager.tapCheckInterval + 0.6, "\(moment) s")
            XCTAssertEqual(heard.released, 0, "\(moment) s")
            routing.shutDown()
        }
    }

    /// The same cut, but the sound comes back by itself. If the app goes quiet a second later, that
    /// cut has nothing to do with it.
    func testGlitchThatPassesIsNotRepairedWheneverItHappens() {
        for moment in momentsBetweenLooks {
            launch()
            let start = audio.time + moment, end = start + 1.2
            audio.frozen = start..<start + 0.1
            audio.sound = { SimulatedAudio.tone($0) * Float(min(1, max(0, 1 - ($0 - end) / 0.2))) }
            XCTAssertEqual(run(moment + 1.2).sound, moment + 1.1, accuracy: 0.03, "\(moment) s")
            run(3)
            XCTAssertEqual(audio.live[0].cutCount, 1, "\(moment) s")
            XCTAssertEqual(audio.routes.count, 1, "\(moment) s")
            routing.shutDown()
        }
    }

    /// The new tap delivers bits of sound, and before the next attempt is due it goes silent. The cuts
    /// that were already counted explain the silence too, so it's made again as soon as it's due.
    func testChoppedTapThatGoesSilentIsMadeAgainAsSoonAsItIsDue() {
        for moment in momentsBetweenLooks {
            launch()
            audio.live[0].tap = .silent
            audio.sound = { Int($0 * 10).isMultiple(of: 2) ? SimulatedAudio.tone($0) : 0 }
            while audio.routes.count == 1 { audio.step() }
            run(1.5 + moment)
            XCTAssertEqual(audio.routes.count, 2, "\(moment) s")
            audio.live[0].tap = .silent
            audio.sound = SimulatedAudio.tone
            run(5)
            XCTAssertEqual(audio.routes.count, 3, "\(moment) s")
            if audio.routes.count == 3 {
                XCTAssertEqual(audio.routes[2].created - audio.routes[1].created, RoutingManager.repairDelays[1], accuracy: 0.1, "\(moment) s")
            }
            routing.shutDown()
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
        XCTAssertEqual(zip(times.dropFirst(), times).map { ($0 - $1).rounded() }, [5, 10, 10, 30, 30, 30])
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

    /// Each buffer has a hole too short to be silence. It isn't mute, so it could go on for hours.
    func testTapWithAHoleInEveryBufferIsMadeAgain() {
        launch()
        audio.live[0].tap = .holes
        let heard = run(3.5)
        XCTAssertEqual(audio.routes.count, 2)
        XCTAssertEqual(heard.released + heard.failed, 0)
        XCTAssertEqual(heard.mostRoutes, 1)
        XCTAssertEqual(run(60).sound, 60, accuracy: 0.03)
        XCTAssertEqual(audio.routes.count, 2)
        XCTAssertEqual(routing.states["music"], active)
    }

    /// The one that failed in real audio: made during a silence, and broken when the sound is back.
    func testTapWithHolesAfterASilenceIsMadeAgain() {
        launch()
        _ = beQuiet(for: 15, fading: false)
        let broken = audio.live[0]
        broken.tap = .holes
        XCTAssertEqual(run(4).released, 0)
        XCTAssertTrue(broken.isStopped)
        XCTAssertEqual(run(5).sound, 5, accuracy: 0.03)
    }

    /// The holes are found whenever they start, and leave nothing behind: if the app then fades out,
    /// that's no reason to make the route again.
    func testTapWithHolesIsMadeAgainOnceWheneverItHappens() {
        for moment in momentsBetweenLooks {
            launch()
            run(moment)
            audio.live[0].tap = .holes
            run(3.5)
            XCTAssertEqual(audio.routes.count, 2, "\(moment) s")
            let start = audio.time
            audio.sound = { SimulatedAudio.tone($0) * Float(max(0, 1 - ($0 - start) / 0.2)) }
            run(5)
            XCTAssertEqual(audio.routes.count, 2, "\(moment) s")
            routing.shutDown()
        }
    }

    /// The new tap has holes, and before the next attempt is due it goes silent. The holes are known by
    /// then, and still explain the silence.
    func testTapWithHolesThatGoesSilentIsMadeAgainAsSoonAsItIsDue() {
        for moment in momentsBetweenLooks {
            launch()
            audio.live[0].tap = .silent
            while audio.routes.count == 1 { audio.step() }
            audio.live[0].tap = .holes
            run(2.5 + moment)
            XCTAssertGreaterThanOrEqual(audio.live[0].cutCount, RoutingManager.brokenTapCuts, "\(moment) s")
            XCTAssertEqual(audio.routes.count, 2, "\(moment) s")
            audio.live[0].tap = .silent
            run(4)
            XCTAssertEqual(audio.routes.count, 3, "\(moment) s")
            if audio.routes.count == 3 {
                XCTAssertEqual(audio.routes[2].created - audio.routes[1].created, RoutingManager.repairDelays[1], accuracy: 0.1, "\(moment) s")
            }
            XCTAssertGreaterThan(run(1).sound, 0.98, "\(moment) s")
            routing.shutDown()
        }
    }

    /// If it's the app that sounds like that, making routes has to end.
    /// Finding the holes takes 1 s with the small buffers, and 4 with the big ones.
    func testAppThatSoundsLikeABrokenTapIsLeftAlone() {
        defer { SimulatedAudio.frames = 32 }
        for frames in [32, 128, 256] {
            SimulatedAudio.frames = frames
            launch()
            audio.sound = { Int(($0 * SimulatedAudio.rate).rounded()) % frames < frames - 6 ? SimulatedAudio.tone($0) : 0 }
            run(300)
            XCTAssertEqual(audio.routes.count, 1 + RoutingManager.repairDelays.count, "\(frames)")
            XCTAssertEqual(routing.states["music"], active, "\(frames)")
            routing.shutDown()
        }
    }

    /// Only some buffers have the hole, as in a real minute that got 243 cuts and no repair.
    func testTapWithHolesInSomeBuffersIsMadeAgain() {
        defer { SimulatedAudio.frames = 32 }
        SimulatedAudio.frames = 128
        launch()
        // As soon each time, if the one before did work for a while.
        for times in 1...3 {
            audio.live[0].tap = .someHoles
            XCTAssertEqual(run(6).released, 0)
            XCTAssertEqual(audio.routes.count, 1 + times)
            XCTAssertEqual(run(RoutingManager.repairMemory + 1).sound, RoutingManager.repairMemory + 1, accuracy: 0.1)
            XCTAssertEqual(audio.routes.count, 1 + times)
        }
        XCTAssertEqual(routing.states["music"], active)
    }

    /// Finding them takes longer than looking for holes in every buffer, but making routes has to end too.
    func testAppThatSoundsLikeATapWithSomeHolesIsLeftAlone() {
        defer { SimulatedAudio.frames = 32 }
        for frames in [128, 256] {
            SimulatedAudio.frames = frames
            launch()
            audio.sound = {
                let frame = Int(($0 * SimulatedAudio.rate).rounded())
                return SimulatedAudio.isInSomeHole(Double(frame / frames) * SimulatedAudio.step, frame % frames) ? SimulatedAudio.tone($0) * 0.01 : SimulatedAudio.tone($0)
            }
            run(300)
            XCTAssertEqual(audio.routes.count, 1 + RoutingManager.repairDelays.count, "\(frames)")
            XCTAssertEqual(routing.states["music"], active, "\(frames)")
            routing.shutDown()
        }
    }

    /// With the buffers and holes per second of real audio, 3 in 100 and in bursts of any length, finding
    /// them takes longer than it looks back. That's no reason to forget the repairs.
    func testAppWithFewHolesInBurstsIsLeftAlone() {
        defer { (SimulatedAudio.frames, SimulatedAudio.rate) = (32, 3000) }
        (SimulatedAudio.frames, SimulatedAudio.rate) = (64, 6000)
        var random: UInt32 = 1
        func next(_ range: ClosedRange<Int>) -> Int {
            random = random &* 1_664_525 &+ 1_013_904_223
            return range.lowerBound + Int(random >> 8) % range.count
        }
        var isHoled: [Bool] = []
        while isHoled.count < 40_000 {
            let burst = next(1...12)
            isHoled += Array(repeating: false, count: burst * next(16...48)) + Array(repeating: true, count: burst)
        }
        launch()
        audio.sound = {
            let frame = Int(($0 * SimulatedAudio.rate).rounded())
            return SimulatedAudio.tone($0) * (frame % 64 >= 48 && isHoled[frame / 64] ? 0.01 : 1)
        }
        run(300)
        XCTAssertEqual(audio.routes.count, 1 + RoutingManager.repairDelays.count)
        // It does take that long: more than the 5 s it looks back.
        let waits = zip(audio.routes, audio.routes.dropFirst()).map { $1.created - $0.created }
        XCTAssertGreaterThan(waits.max() ?? 0, 5)
        XCTAssertEqual(routing.states["music"], active)
    }

    /// The last repair worked, and the app pauses before that's certain. An hour later nothing of that
    /// counts any more, and after a short pause there's one more attempt, as with any other repair.
    func testRepairsBeforeAPauseDoNotStopTheOnesAfterIt() {
        defer { SimulatedAudio.frames = 32 }
        SimulatedAudio.frames = 128
        for (duration, more) in [(3600.0, RoutingManager.repairDelays.count), (10, 1)] {
            launch()
            while audio.routes.count <= RoutingManager.repairDelays.count, audio.time < 120 {
                audio.live[0].tap = .someHoles
                audio.step()
            }
            let before = audio.routes.count
            XCTAssertEqual(before, 1 + RoutingManager.repairDelays.count)
            run(3)
            pause(for: duration)
            XCTAssertEqual(audio.routes.count, before, "\(duration) s")
            resume()
            let start = audio.time
            while audio.time < start + 120 {
                audio.live[0].tap = .someHoles
                audio.step()
                if duration > 60, audio.time < start + 7, audio.time > start + 6 { XCTAssertEqual(audio.routes.count, before + 1) }
            }
            XCTAssertEqual(audio.routes.count, before + more, "\(duration) s")
            routing.shutDown()
        }
    }

    /// The same without pausing: many apps play silence instead, and looking after it is trouble too.
    func testRepairsBeforeALongSilenceDoNotStopTheOnesAfterIt() {
        defer { SimulatedAudio.frames = 32 }
        SimulatedAudio.frames = 128
        launch()
        while audio.routes.count <= RoutingManager.repairDelays.count, audio.time < 120 {
            audio.live[0].tap = .someHoles
            audio.step()
        }
        run(3)
        _ = beQuiet(for: 600, fading: true)
        let before = audio.routes.count
        audio.live[0].tap = .someHoles
        run(6)
        XCTAssertEqual(audio.routes.count, before + 1)
    }

    /// A helper of the app joins after each repair, and its route is made again for that.
    func testRebuildingTheRouteDoesNotForgetTheRepairs() {
        defer { SimulatedAudio.frames = 32 }
        SimulatedAudio.frames = 128
        launch()
        audio.sound = {
            let frame = Int(($0 * SimulatedAudio.rate).rounded())
            return SimulatedAudio.isInSomeHole(Double(frame / 128) * SimulatedAudio.step, frame % 128) ? SimulatedAudio.tone($0) * 0.01 : SimulatedAudio.tone($0)
        }
        var helpers: [AudioObjectID] = [], count = 1
        let start = audio.time
        while audio.time < start + 300 {
            run(1)
            guard audio.routes.count > count, helpers.count < 10 else { continue }
            helpers.append(101 + AudioObjectID(helpers.count))
            run(1)
            setPlaying(true, processes: [100] + helpers)
            count = audio.routes.count
        }
        XCTAssertEqual(helpers.count, RoutingManager.repairDelays.count)
        XCTAssertEqual(audio.routes.count, 1 + 2 * RoutingManager.repairDelays.count)
        XCTAssertEqual(routing.states["music"], active)
    }

    /// A repair that worked doesn't count against the next one.
    func testEveryTapWithHolesIsRepairedAsQuickly() {
        launch()
        for times in 1...5 {
            audio.live[0].tap = .holes
            run(3.5)
            XCTAssertEqual(audio.routes.count, 1 + times)
            run(2)
        }
        XCTAssertEqual(audio.routes.count, 6)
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
                XCTAssertLessThan(audio.routes.count, 15, name)
                routing.shutDown()
            }
        }
    }

    /// The app is quiet for a while, stopping dead or fading out, and plays again.
    private func beQuiet(for quiet: Double, fading: Bool) -> Heard {
        let start = audio.time
        audio.sound = { time in
            guard time >= start, time < start + quiet else { return SimulatedAudio.tone(time) }
            return fading ? SimulatedAudio.tone(time) * Float(max(0, 1 - (time - start) / 0.2)) : 0
        }
        return run(quiet)
    }

    /// Attempts made while the app is quiet prove nothing: the last tap can turn out to be broken when
    /// the sound is back, and nothing tells. In real audio it left an app mute from 15 s to 35.
    func testTapThatBreaksDuringAShortSilenceIsMadeAgainSoon() {
        for fading in [false, true] {
            for quiet in [2.0, 5, 8, 12, 15, 20, 25] {
                let name = "\(quiet) s, fading: \(fading)"
                launch()
                let silent = beQuiet(for: quiet, fading: fading)
                audio.live[0].tap = .silent
                let after = run(12)
                XCTAssertLessThan(after.firstSound ?? .infinity, 11, name)
                XCTAssertEqual(silent.released + after.released + silent.failed + after.failed, 0, name)
                XCTAssertEqual(after.mostRoutes, 1, name)
                XCTAssertEqual(after.state, active, name)
                XCTAssertGreaterThan(run(1).sound, 0.98, name)
                routing.shutDown()
            }
        }
    }

    /// The attempts made while it was quiet don't count against a tap that then delivers pieces.
    func testTapThatDeliversPiecesAfterASilenceIsMadeAgain() {
        for fading in [false, true] {
            for quiet in [15.0, 40, 100] {
                let name = "\(quiet) s, fading: \(fading)"
                launch()
                for _ in 0..<3 { // Each silence starts over.
                    XCTAssertEqual(beQuiet(for: quiet, fading: fading).released, 0, name)
                    let broken = audio.live[0]
                    broken.tap = .pieces
                    XCTAssertEqual(run(7).released, 0, name)
                    XCTAssertTrue(broken.isStopped, name)
                    let count = audio.routes.count
                    XCTAssertEqual(run(5).sound, 5, accuracy: 0.03, name)
                    XCTAssertEqual(audio.routes.count, count, name)
                    XCTAssertEqual(routing.states["music"], active, name)
                }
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

    // MARK: Pauses

    /// Many players fade out, so there's no cut to notice. Past the grace the device stops.
    private func pause(for duration: Double) {
        let start = audio.time
        audio.sound = { SimulatedAudio.tone($0) * Float(max(0, 1 - ($0 - start) / 0.2)) }
        run(0.3)
        setPlaying(false)
        audio.sound = { _ in 0 }
        run(duration)
    }

    private func resume(playing sound: @escaping (Double) -> Float = SimulatedAudio.tone) {
        audio.sound = sound
        setPlaying(true)
    }

    private let longPause = RoutingManager.idleGrace + 5

    func testRouteThatResumesMuteIsMadeAgain() {
        for volume: Float in [1, 0.5] {
            for duration in [5, longPause] {
                let name = "\(duration) s at \(volume)"
                launch(AppPreference(deviceUID: "headphones", volume: volume))
                let old = audio.live[0]
                pause(for: duration)
                XCTAssertEqual(old.isRunning, duration < RoutingManager.idleGrace, name)
                if old.isRunning { old.tap = .silent } else { audio.resumesBroken = 1 }
                resume()
                let heard = run(4)
                XCTAssertTrue(old.isStopped, name)
                XCTAssertEqual(audio.routes.count, 2, name)
                XCTAssertEqual(audio.live.map { $0.device?.uid }, ["headphones"], name)
                XCTAssertEqual(heard.firstSound ?? .infinity, RoutingManager.resumeSilence, accuracy: 0.2, name)
                XCTAssertEqual(heard.released + heard.failed, 0, name)
                XCTAssertEqual(heard.mostRoutes, 1, name)
                XCTAssertEqual(heard.peak, 0.3 * volume, accuracy: 0.01, name)
                XCTAssertEqual(heard.state, active, name)
                let after = run(60)
                XCTAssertEqual(after.sound, 60, accuracy: 0.03, name)
                XCTAssertEqual(audio.routes.count, 2, name)
                routing.shutDown()
            }
        }
    }

    func testHelperJoiningOnResumeDoesNotHideAMuteTap() {
        for duration in [5, longPause] {
            launch()
            pause(for: duration)
            audio.bornBroken = 1
            audio.sound = SimulatedAudio.tone
            setPlaying(true, processes: [100, 101])
            let heard = run(4)
            XCTAssertEqual(audio.routes.count, 3)
            XCTAssertEqual(heard.leaked, 0)
            XCTAssertLessThan(heard.firstSound ?? .infinity, 3.1)
            routing.shutDown()
        }
    }

    func testFormatChangeDuringResumeKeepsTrackingAndHoldsFailedRepairs() {
        var headphones = OutputDevice.headphones
        headphones.format.sampleRate = 44_100
        for volume: Float in [1, 0.5] {
            launch(AppPreference(deviceUID: "headphones", volume: volume))
            pause(for: longPause)
            resume()
            audio.bornBroken = 1
            routing.update(devices: [.speakers, headphones, .monitor], defaultDeviceUID: "speakers")
            XCTAssertEqual(audio.routes.count, 2)
            let heard = run(4)
            XCTAssertEqual(audio.routes.count, 3)
            XCTAssertEqual(heard.leaked, 0)
            XCTAssertGreaterThan(heard.sound, 0.9)
            routing.shutDown()

            // This time the format changes while the failed repair is waiting to retry.
            launch(AppPreference(deviceUID: "headphones", volume: volume))
            pause(for: longPause)
            let old = audio.live[0]
            audio.resumesBroken = 1
            audio.failingDevice = "headphones"
            resume()
            XCTAssertEqual(run(4).leaked, 0)
            XCTAssertTrue(hasFailed)
            routing.update(devices: [.speakers, headphones, .monitor], defaultDeviceUID: "speakers")
            XCTAssertEqual(run(4).leaked, 0)
            XCTAssertFalse(old.isStopped)
            XCTAssertFalse(old.isRunning)
            audio.failingDevice = nil
            let recovered = run(6)
            XCTAssertEqual(recovered.leaked, 0)
            XCTAssertGreaterThan(recovered.sound, 0.9)
            XCTAssertEqual(audio.live.first?.device, headphones)
            routing.shutDown()
        }
    }

    func testFailedResumeRepairHoldsTheOldRouteUntilRetriesRunOut() {
        for volume: Float in [1, 0.5] {
            launch(AppPreference(deviceUID: "headphones", volume: volume))
            pause(for: longPause)
            let old = audio.live[0]
            audio.resumesBroken = 1
            audio.failingDevice = "headphones"
            resume()
            XCTAssertEqual(run(52).leaked, 0)
            XCTAssertFalse(old.isStopped)
            XCTAssertFalse(old.isRunning)
            run(6)
            XCTAssertTrue(old.isStopped)
            XCTAssertGreaterThan(run(1).leaked, 0.98)
            if volume < 1 { XCTAssertEqual(run(1).peak, 0.3 * volume, accuracy: 0.01) }
            routing.shutDown()
        }
    }

    func testUnheardRepairWaitsForFirstCallbackAfterLongPause() {
        launch()
        pause(for: longPause)
        resume(playing: { _ in 0 })
        run(4)
        XCTAssertEqual(audio.routes.count, 2)
        setPlaying(false)
        run(65)
        audio.startDelay = 2.5
        resume()
        let heard = run(4)
        XCTAssertEqual(audio.routes.count, 2)
        XCTAssertEqual(heard.firstSound ?? .infinity, 2.5, accuracy: 0.1)
    }

    /// Each time is new trouble, with nothing held against it.
    func testEveryMuteResumeIsRepairedAsQuickly() {
        launch()
        for times in 1...2 {
            pause(for: longPause)
            audio.resumesBroken = 1
            resume()
            XCTAssertLessThan(run(4).firstSound ?? .infinity, 2.2)
            XCTAssertEqual(audio.routes.count, 1 + times)
        }
    }

    func testRouteThatResumesWellIsLeftAlone() {
        launch()
        for duration in [1, 5, longPause, 1, longPause] {
            pause(for: duration)
            resume()
            let heard = run(20)
            XCTAssertEqual(heard.sound, 20, accuracy: 0.03)
            XCTAssertEqual(heard.state, active)
        }
        // It needs a moment to load.
        pause(for: longPause)
        var start = audio.time
        resume { [start] in $0 < start + 1.5 ? 0 : SimulatedAudio.tone($0) }
        XCTAssertEqual(run(5).sound, 3.5, accuracy: 0.03)
        // An alert, over before anyone looks, from an app that doesn't stop playing right away.
        pause(for: longPause)
        start = audio.time
        resume { [start] in SimulatedAudio.tone($0) * Float(max(0, 1 - ($0 - start) / 0.5)) }
        XCTAssertEqual(run(9).state, active)
        XCTAssertEqual(audio.routes.count, 1)
    }

    /// The app stops dead and pauses before anyone looks. The pause explains the cut, so on resuming
    /// it has its moment to load.
    func testDeadStopOnPausingIsNotRepairedOnResuming() {
        for moment in [0.1, 0.4, 0.7, 0.9] {
            for duration in [5, longPause] {
                let name = "\(moment) s, \(duration) s"
                launch()
                run(moment)
                audio.sound = { _ in 0 }
                run(0.05)
                XCTAssertEqual(audio.live[0].cutCount, 1, name)
                setPlaying(false)
                run(duration)
                let start = audio.time
                resume { $0 < start + 1.5 ? 0 : SimulatedAudio.tone($0) }
                XCTAssertEqual(run(5).sound, 3.5, accuracy: 0.03, name)
                XCTAssertEqual(audio.routes.count, 1, name)
                routing.shutDown()
            }
        }
    }

    /// Bluetooth can take seconds. Until the device asks for audio there's nothing to hear.
    func testDeviceThatIsSlowToResumeIsWaitedFor() {
        launch()
        pause(for: longPause)
        audio.startDelay = 2.5
        let start = audio.time
        resume { $0 < start + 3.5 ? 0 : SimulatedAudio.tone($0) }
        let heard = run(6)
        XCTAssertEqual(audio.routes.count, 1)
        XCTAssertEqual(heard.sound, 2.5, accuracy: 0.03)
        XCTAssertEqual(heard.released + heard.failed, 0)
    }

    /// Nothing says that the app has anything to play, so making routes has to end.
    func testMuteResumesThatCannotBeRepairedAreGivenUp() {
        launch()
        pause(for: longPause)
        audio.resumesBroken = 1
        audio.bornBroken = .max
        let resumed = audio.time
        resume()
        var heard = run(200)
        XCTAssertEqual(audio.routes.dropFirst().map { ($0.created - resumed).rounded() }, [2, 7, 37])
        XCTAssertEqual(heard.released + heard.failed, 0)
        XCTAssertEqual(heard.state, .waitingForSound)

        // Pausing and resuming is what anyone would try. It gets one more attempt.
        pause(for: 5)
        resume()
        run(100)
        XCTAssertEqual(audio.routes.count, 5)

        // Choosing the device again starts over, and it still ends.
        routing.setDevice(.headphones, for: "music")
        run(200)
        XCTAssertEqual(audio.routes.count, 5 + RoutingManager.repairDelays.count)

        // If the sound comes back by itself, it's noticed.
        audio.live[0].tap = .good
        run(1.1)
        heard = run(1)
        XCTAssertEqual(heard.state, active)
        XCTAssertGreaterThan(heard.sound, 0.98)
        XCTAssertEqual(audio.routes.count, 5 + RoutingManager.repairDelays.count)
    }

    /// Someone looking for the sound, or an app that comes and goes without playing anything.
    func testResumingAgainAndAgainDoesNotMakeRoutesFaster() {
        let duration = 300.0, delay = RoutingManager.repairDelays.last!
        for (playing, paused) in [(1.5, 0.5), (3, 1), (5, 40)] {
            launch()
            pause(for: longPause)
            let start = audio.time
            while audio.time < start + duration {
                setPlaying(true)
                run(playing)
                setPlaying(false)
                XCTAssertEqual(run(paused).released, 0)
            }
            let times = audio.routes.dropFirst().map(\.created)
            XCTAssertEqual(times.isEmpty, playing < RoutingManager.resumeSilence, "\(playing) s, \(paused) s")
            XCTAssertLessThanOrEqual(times.count, 3 + Int(duration / delay), "\(playing) s, \(paused) s")
            for (time, next) in zip(times.dropFirst(2), times.dropFirst(3)) {
                XCTAssertGreaterThanOrEqual(next - time, delay - 0.1, "\(playing) s, \(paused) s")
            }
            routing.shutDown()
        }
    }

    /// What was wrong before the pause still has to be fixed, however long it takes.
    func testPausingDoesNotGiveUpOnATapThatBrokeWhilePlaying() {
        launch()
        audio.live[0].tap = .silent
        audio.bornBroken = .max
        run(50)
        setPlaying(false)
        run(5)
        setPlaying(true)
        run(100)
        audio.bornBroken = 0
        XCTAssertEqual(run(33).released, 0)
        XCTAssertGreaterThan(run(1).sound, 0.98)
    }

    /// A device that doesn't answer isn't a mute tap, and there's somewhere else to play.
    func testDeviceThatDoesNotAnswerOnResumingIsReportedAsBefore() {
        launch(AppPreference(deviceUID: "headphones", volume: 0.5))
        pause(for: longPause)
        audio.brokenDevices = ["headphones"]
        resume()
        XCTAssertEqual(run(RoutingManager.responseTimeout + 0.2).released, 0)
        XCTAssertTrue(hasFailed)
        XCTAssertEqual(audio.live.map { $0.device?.uid }, ["speakers"])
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
        audio.brokenDevices = ["headphones"]
        run(2 * RoutingManager.stallCheckInterval)
        XCTAssertTrue(audio.live.isEmpty || audio.routes.count > 2, "\(routing.states)")
    }

    // MARK: Devices that break

    private var hasFailed: Bool { if case .failed = routing.states["music"] { true } else { false } }

    /// It's still listed, but it doesn't ask for audio any more. With the app quiet or frozen, all
    /// that comes from the tap is the same as if the device worked.
    func testDeviceThatBreaksAfterARepairIsReported() {
        let cases: [(preference: AppPreference, fallback: FallbackOutput, substitute: String?)] = [
            (AppPreference(deviceUID: "headphones"), .systemDefault, "headphones"), // Only holding the app back.
            (AppPreference(deviceUID: "headphones", volume: 0.5), .systemDefault, "speakers"),
            (AppPreference(deviceUID: "headphones", isMuted: true), .systemDefault, nil),
            (AppPreference(deviceUID: "headphones"), .silence, nil),
            (AppPreference(deviceUID: "headphones"), .device(uid: "monitor", name: "Monitor"), "monitor"),
        ]
        for (preference, fallback, substitute) in cases {
            for silenceStarts in [true, false] {
                for isFrozen in [true, false] {
                    let name = "\(preference), \(fallback), silence starts the device: \(silenceStarts), frozen: \(isFrozen)"
                    launch(preference, fallback: fallback) { $0.silenceStartsTheDevice = silenceStarts }
                    if isFrozen {
                        // The app is back in 3 s. The device isn't.
                        audio.freeze(for: 3)
                        run(2)
                    } else {
                        let start = audio.time
                        audio.sound = { $0 >= start && $0 < start + 20 ? 0 : SimulatedAudio.tone($0) }
                        run(4)
                        XCTAssertEqual(routing.states["music"], .waitingForSound, name)
                    }
                    XCTAssertEqual(audio.routes.count, 2, name)
                    audio.brokenDevices = ["headphones"]
                    var heard = run(16)
                    XCTAssertTrue(hasFailed, name)
                    XCTAssertEqual(heard.released, 0, name)
                    XCTAssertEqual(audio.live.map { $0.device?.uid }, [substitute], name)
                    heard = run(30)
                    XCTAssertTrue(hasFailed, name)
                    XCTAssertEqual(heard.released, 0, name)
                    XCTAssertEqual(heard.waiting, 0, name)
                    XCTAssertLessThan(heard.peak, 0.3 * preference.gain + 0.001, name)
                    if let substitute, substitute != "headphones" { XCTAssertGreaterThan(run(1).sound, 0.98, name) }

                    audio.brokenDevices = []
                    routing.retry("music")
                    heard = run(4)
                    XCTAssertEqual(heard.released, 0, name)
                    XCTAssertEqual(heard.state, active, name)
                    XCTAssertEqual(audio.live.map { $0.device?.uid }, ["headphones"], name)
                    if preference.gain > 0 { XCTAssertGreaterThan(run(1).sound, 0.98, name) }
                    routing.shutDown()
                }
            }
        }
    }

    /// With no attempts left it's a broken device like any other, and at 100% that means what
    /// was chosen for it: the system default.
    func testDeviceThatNeverComesBackIsGivenUpInTheEnd() {
        launch()
        audio.freeze(for: 3)
        run(2)
        audio.brokenDevices = ["headphones"]
        XCTAssertEqual(run(60).released, 0)
        run(60)
        XCTAssertTrue(audio.live.isEmpty)
        XCTAssertTrue(hasFailed)
        audio.brokenDevices = []
        routing.retry("music")
        XCTAssertEqual(run(4).state, active)
        XCTAssertGreaterThan(run(1).sound, 0.98)
    }

    /// A short sound goes by between two looks, and the pause is long enough to stop the device.
    func testDeviceThatBreaksDuringAPauseIsReported() {
        launch()
        let start = audio.time
        audio.sound = { $0 < start || (3...3.3).contains($0 - start) || $0 > start + 40 ? SimulatedAudio.tone($0) : 0 }
        while audio.routes.count == 1 { audio.step() }
        run(start + 3.4 - audio.time)
        XCTAssertTrue(audio.live[0].hasSounded)
        setPlaying(false)
        run(35)
        XCTAssertFalse(audio.live[0].isRunning)
        audio.brokenDevices = ["headphones"]
        setPlaying(true)
        XCTAssertEqual(run(4).released, 0)
        XCTAssertTrue(hasFailed)
    }

    /// Each resume gives the device its time again. It's the app that is quiet.
    func testPausingAQuietAppAgainAndAgainIsNotABrokenDevice() {
        for silenceStarts in [true, false] {
            launch { $0.silenceStartsTheDevice = silenceStarts }
            let start = audio.time
            audio.sound = { $0 < start || $0 > start + 200 ? SimulatedAudio.tone($0) : 0 }
            for cycle in 1...25 {
                let quiet = run(6)
                setPlaying(false)
                let paused = run(2)
                setPlaying(true)
                XCTAssertEqual(quiet.released + paused.released, 0, "cycle \(cycle), silence starts the device: \(silenceStarts)")
                XCTAssertEqual(quiet.failed + paused.failed, 0, "cycle \(cycle), silence starts the device: \(silenceStarts)")
            }
            run(1)
            XCTAssertGreaterThan(run(1).sound, 0.98)
            routing.shutDown()
        }
    }

    /// If macOS made the device wait for a sound no matter what, a frozen app would look like a
    /// broken device again. Even so it's not let go of while there are attempts left.
    func testAppIsHeldEvenIfTheDeviceDoesNotStartAtOnce() {
        for duration in [3.0, 6, 12, 40] {
            launch { ($0.silenceStartsTheDevice, $0.startingAtOnceWorks) = (false, false) }
            audio.freeze(for: duration)
            XCTAssertEqual(run(duration).released, 0)
            XCTAssertEqual(run(32).released, 0)
            XCTAssertGreaterThan(run(1).sound, 0.98)
            XCTAssertEqual(routing.states["music"], active)
            routing.shutDown()
        }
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

    /// After sleep nothing says that the device was working, so there's no repair to hold on to.
    func testBrokenDeviceOnWakingIsLikeAnyOther() {
        launch()
        audio.live[0].tap = .silent
        audio.bornBroken = .max
        run(10)
        audio.brokenDevices = ["headphones"]
        routing.systemWillSleep()
        routing.systemDidWake()
        run(3.1)
        XCTAssertTrue(audio.live.isEmpty)
        XCTAssertTrue(hasFailed)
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
        pause(for: longPause)
        setPlaying(true)
        run(20)
        XCTAssertEqual(audio.routes.count, 1)
    }
}
