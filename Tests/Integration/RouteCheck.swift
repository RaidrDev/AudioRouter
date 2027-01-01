import AppKit
import AVFoundation
import Combine
import CoreAudio

/// Routes a real app with real process taps between two loopback devices and listens to what
/// comes out of each. It changes the default output, so it only runs on a disposable machine:
/// see run.sh.
@main
struct RouteCheck {
    static let playerID = "dev.raidr.audiorouter.toneplayer"

    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            do {
                try await run()
            } catch {
                Report.fail("aborted: \((error as? CoreAudioError)?.logDescription ?? "\(error)")")
            }
            Report.finish()
        }
        app.run()
    }

    @MainActor static func run() async throws {
        guard ProcessInfo.processInfo.environment["AR_DISPOSABLE_MACHINE"] == "1" else {
            return Report.fail("refusing to run: this changes the default output device")
        }
        Report.note("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        let devices = OutputDevice.listAll()
        for device in devices { Report.note("device \(device.name): out \(device.format.streamChannelCounts), \(device.format.inputStreamCount) input streams, \(device.format.sampleRate) Hz") }
        guard let two = devices.first(where: { $0.name.contains("2ch") }),
              let sixteen = devices.first(where: { $0.name.contains("16ch") })
        else { return Report.fail("loopback devices not found") }
        let permission = AudioCapturePermission.currentStatus()
        Report.check(permission == .authorized, "audio capture permission is readable and granted (\(permission))")
        Report.note("microphone permission, for listening to the loopback devices: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue) (3 is granted)")

        checkTheChecks()
        try await route(from: sixteen, to: two)
        try await route(from: two, to: sixteen)
        try await wholeApp(defaultDevice: sixteen, target: two)
        try await followingTheDefault(first: two, second: sixteen)
        try await deviceVolume(on: two)
        try await equalizer(on: two)
        try await transitions(first: two, second: sixteen)
        try await whenNothingWorks(first: two, second: sixteen)
        try await startingWithoutSound(first: two, second: sixteen)
        try await freezes(first: two, second: sixteen)
        try await digitalSilence(first: two, second: sixteen)
        try await longRun(from: sixteen, to: two)
        try await longRun(from: two, to: sixteen)

        Report.section("Cuts")
        // By chance it's about one run in 750. More often than that, something cuts the sound.
        Report.check(Report.repeats < 3, "fewer than 3 measurements had to be repeated because of a cut (\(Report.repeats))")
        Report.notice("\(Report.repeats) measurements repeated because of a cut")
    }

    /// Cuts made on purpose, to be sure that they are noticed.
    @MainActor static func checkTheChecks() {
        Report.section("The detector")
        func cuts(volume: Double = 0.25, _ change: (inout [Float]) -> Void) -> [CutDetector.Cut] {
            var samples = (0..<24_000).map { Float(sin(2 * .pi * 1000 * Double($0) / 48_000) * volume) }
            change(&samples)
            var detector = CutDetector(frequency: 1000, sampleRate: 48_000)
            for sample in samples { detector.add(sample) }
            return detector.cuts
        }
        Report.check(cuts { _ in }.isEmpty, "a clean tone has none")
        Report.check(cuts { $0[9_000..<9_480] = ArraySlice(repeating: 0, count: 480) }.count == 1, "10 ms of silence")
        Report.check(cuts(volume: 0.125) { $0[9_000..<9_012] = ArraySlice(repeating: 0, count: 12) }.count == 1, "a quarter of a millisecond, at half volume")
        Report.check(cuts { $0.removeSubrange(9_000..<9_512) }.count == 1, "a lost buffer, without any silence")
        Report.check(cuts { $0[2_400...] = ArraySlice(repeating: 0, count: 21_600) }.count == 1, "sound that never comes back")
        Report.check(cuts { $0[..<21_600] = ArraySlice(repeating: 0, count: 21_600) }.count == 1, "sound that comes late")
        Report.check(cuts { $0[4_800..<4_900] = ArraySlice(repeating: 0, count: 100); $0[14_400..<14_500] = ArraySlice(repeating: 0, count: 100) }.count == 2, "two cuts are two")

        func minute(_ route: (Int, Double), _ control: (Int, Double), repairs: Int = 0) -> Minute {
            Minute(routeCuts: route.0, routeTime: route.1, controlCuts: control.0, controlTime: control.1, repairs: repairs)
        }
        let verdicts: [(String, Minute, Minute.Verdict)] = [
            ("nothing", minute((0, 0), (0, 0)), .good),
            ("4 cuts more than the control", minute((7, 0.6), (3, 0.1)), .good),
            ("5 more", minute((8, 0.1), (3, 0.1)), .bad),
            ("half a second more", minute((2, 0.55), (0, 0.05)), .good),
            ("a bit over", minute((2, 0.56), (0, 0.05)), .bad),
            ("a long silence", minute((1, 4.9), (0, 0)), .bad),
            ("2 repairs", minute((8, 3.5), (0, 0), repairs: 2), .good),
            ("2 repairs and a cut too many", minute((9, 3.5), (0, 0), repairs: 2), .bad),
            ("2 repairs that took too long", minute((8, 3.51), (0, 0), repairs: 2), .bad),
            ("3 repairs", minute((0, 0), (0, 0), repairs: 3), .bad),
            ("8 cuts in the control", minute((8, 0.5), (8, 0.5)), .good),
            ("9 cuts in the control", minute((0, 0), (9, 0.1)), .invalid),
            ("a control that is broken for too long", minute((0, 0), (1, 0.51)), .invalid),
            ("everything broken", minute((110, 9), (100, 9), repairs: 5), .invalid),
        ]
        for (name, minute, verdict) in verdicts { Report.check(minute.verdict == verdict, "a minute with \(name) is \(verdict)") }
        let (good, bad, invalid) = (Minute.Verdict.good, Minute.Verdict.bad, Minute.Verdict.invalid)
        Report.check([[good], [bad, good], [invalid, good]].allSatisfy(Minute.passes), "a good minute passes, the first or the second time")
        Report.check(![[bad], [invalid], [bad, bad], [bad, invalid], [invalid, bad], [invalid, invalid], [bad, bad, good]].contains(where: Minute.passes), "and nothing else does")
    }

    // MARK: One route at a time

    @MainActor static func route(from original: OutputDevice, to target: OutputDevice) async throws {
        Report.section("\(original.name) → \(target.name)")
        try SystemAudioObject.setDefaultOutputDevice(original.objectID)
        let player = try await launchPlayer()
        Report.note("player launched")
        let atOriginal = try Recorder(original), atTarget = try Recorder(target)
        Report.note("listening")

        var heard = await atOriginal.listenForTone()
        Report.check(heard.left.isTone(1000), "before routing it plays on the original device (\(heard))")

        let process = try await playerProcess()
        let source = original.format.channelCount > 2 ? original : nil
        var route = try ProcessRouter(process: process, outputDevice: target, source: source, gain: 1)
        defer { route.stop() }
        try await Task.sleep(for: .milliseconds(300))
        heard = await atOriginal.listen()
        Report.check(heard.isSilent, "a prepared route silences the original device before starting (\(heard))")

        heard = try await atTarget.listenToEntrance(of: route)
        if heard.lostBuffers {
            Report.notice("repeating the entrance with a new route after buffer loss (entrance \(heard.entrance), \(heard))")
            route.stop()
            route = try ProcessRouter(process: process, outputDevice: target, source: source, gain: 1)
            try await Task.sleep(for: .milliseconds(300))
            heard = try await atTarget.listenToEntrance(of: route)
            if heard.lostBuffers {
                Report.notice("buffer loss on the repeated entrance (entrance \(heard.entrance), \(heard))")
            }
        }
        Report.check(heard.entrance < 0.02, "it comes in without a click (\(heard.entrance))")
        heard = await atTarget.listenForTone()
        Report.check(heard.left.isTone(1000) && heard.right.isTone(500), "left and right arrive on the right channels, at the right pitch (\(heard))")
        Report.check(abs(heard.left.peak - 0.25) < 0.02, "at the original level (\(heard.left.peak))")
        Report.check(heard.othersPeak == 0, "nothing on the other channels")
        heard = await atOriginal.listen()
        Report.check(heard.isSilent, "nothing leaks to the original device (\(heard))")

        route.gain = 0.5
        try await Task.sleep(for: .milliseconds(300))
        heard = await atTarget.listenForTone()
        Report.check(abs(heard.left.peak - 0.125) < 0.02, "volume applies (\(heard))")

        route.suspend()
        try await Task.sleep(for: .milliseconds(500))
        let suspendedTarget = await atTarget.listen(), suspendedOriginal = await atOriginal.listen()
        Report.check(suspendedTarget.isSilent && suspendedOriginal.isSilent, "a suspended route is silent everywhere")

        route.gain = 1
        try route.start()
        try await Task.sleep(for: .milliseconds(500))
        heard = await atTarget.listenForTone()
        Report.check(heard.left.isTone(1000), "it plays again after resuming (\(heard))")

        route.stop()
        try await Task.sleep(for: .milliseconds(500))
        heard = await atOriginal.listenForTone()
        Report.check(heard.left.isTone(1000), "removing the route gives the app back to macOS (\(heard))")

        let silence = try ProcessRouter(process: process, outputDevice: nil, gain: 0)
        defer { silence.stop() }
        try await Task.sleep(for: .milliseconds(500))
        let silencedOriginal = await atOriginal.listen(), silencedTarget = await atTarget.listen()
        Report.check(silencedOriginal.isSilent && silencedTarget.isSilent, "without a device, the route only silences the app")
        silence.stop()
        try await quit(player)
    }

    // MARK: The whole app, without its panel

    @MainActor static func wholeApp(defaultDevice: OutputDevice, target: OutputDevice) async throws {
        Report.section("Whole app, panel never opened")
        try SystemAudioObject.setDefaultOutputDevice(defaultDevice.objectID)
        // Not this app's own bundle ID: macOS refuses to open that one as a suite.
        let defaults = UserDefaults(suiteName: "dev.raidr.audiorouter.routecheck.preferences")!
        AppPreferenceStore(defaults: defaults).save([playerID: AppPreference(deviceUID: target.uid, deviceName: target.name, volume: 0.5)])
        let services = AppServices(routing: RoutingManager(store: AppPreferenceStore(defaults: defaults)))
        services.start()
        defer { services.routing.shutDown() }
        let atTarget = try Recorder(target), atDefault = try Recorder(defaultDevice)

        var player = try await launchPlayer()
        var delay = await atTarget.waitForSound(timeout: 5)
        Report.check(delay.map { $0 < 2 } ?? false, "saved route is applied when the app starts (\(delay.map { "\($0) s" } ?? "never"))")
        try await Task.sleep(for: .milliseconds(300))
        let heard = await atTarget.listenForTone()
        Report.check(abs(heard.left.peak - 0.125) < 0.02, "with its saved volume (\(heard.left.peak))")

        try await quit(player)
        try await Task.sleep(for: .seconds(1))
        player = try await launchPlayer()
        delay = await atTarget.waitForSound(timeout: 5)
        Report.check(delay.map { $0 < 2 } ?? false, "relaunched app returns to its device (\(delay.map { "\($0) s" } ?? "never"))")

        kill(player.processIdentifier, SIGUSR1)
        try await Task.sleep(for: .seconds(RoutingManager.idleGrace - 5))
        let before = assertions()
        try await Task.sleep(for: .seconds(9))
        // The recorders keep the devices running, so look only at what this route holds.
        Report.check(before.contains("AudioRouter-") || before.contains("context.preventuseridlesleep"), "while a route runs, macOS keeps the Mac awake")
        let quiet = await atTarget.listen()
        Report.check(quiet.isSilent, "the paused app is silent")
        atDefault.reset()
        kill(player.processIdentifier, SIGUSR2)
        delay = await atTarget.waitForSound(timeout: 5)
        Report.check(delay.map { $0 < 2 } ?? false, "it resumes on its device (\(delay.map { "\($0) s" } ?? "never"))")
        Report.check(atDefault.peakSinceReset == 0, "without a sound on the default output (\(atDefault.peakSinceReset))")
        try await quit(player)
    }

    // MARK: Volume without a device, and silence

    @MainActor static func followingTheDefault(first: OutputDevice, second: OutputDevice) async throws {
        Report.section("Volume on the system default, and silence")
        try SystemAudioObject.setDefaultOutputDevice(first.objectID)
        let atFirst = try Recorder(first), atSecond = try Recorder(second)

        // Without AudioRouter first. If the player didn't follow the default output by itself,
        // the silence below would say nothing about the routes.
        var player = try await launchPlayer()
        try await Task.sleep(for: .seconds(1))
        try SystemAudioObject.setDefaultOutputDevice(second.objectID)
        try await Task.sleep(for: .seconds(2))
        var heard = await atSecond.listenForTone()
        Report.check(heard.left.isTone(1000), "without AudioRouter, the test player follows a new default output (\(heard))")
        try await quit(player)
        try SystemAudioObject.setDefaultOutputDevice(first.objectID)

        let defaults = UserDefaults(suiteName: "dev.raidr.audiorouter.routecheck.preferences")!
        let store = AppPreferenceStore(defaults: defaults)
        store.save([playerID: AppPreference(volume: 0.5)])
        store.saveFallback(.silence)
        let services = AppServices(routing: RoutingManager(store: store))
        services.start()
        defer { services.routing.shutDown() }
        func note(_ moment: String) {
            let process = services.processStore.processes.first { $0.id == playerID }
            Report.note("\(moment): playing \(process?.isRunningAudio ?? false) on \(process?.outputDeviceIDs ?? []) of \([first.objectID, second.objectID]), \(services.routing.states[playerID].map { "\($0)" } ?? "no state")")
        }
        player = try await launchPlayer()
        defer { player.terminate() }

        try await Task.sleep(for: .seconds(2))
        note("on the first")
        heard = await atFirst.listenForTone()
        Report.check(heard.left.isTone(1000) && abs(heard.left.peak - 0.125) < 0.02, "volume applies on the default output (\(heard))")

        try SystemAudioObject.setDefaultOutputDevice(second.objectID)
        try await Task.sleep(for: .seconds(2))
        note("on the second")
        heard = await atSecond.listenForTone()
        let left = await atFirst.listen()
        Report.check(heard.left.isTone(1000) && abs(heard.left.peak - 0.125) < 0.02, "it follows a new default output, with its volume (\(heard))")
        Report.check(left.isSilent, "and leaves the previous one (\(left))")

        // Stands in for a disconnected device: the VM's devices can't be unplugged.
        let missing = OutputDevice(objectID: .unknown, uid: "not-connected", name: "Not connected", transportType: 0)
        services.routing.setVolume(1.5, for: playerID)
        services.routing.setFallback(.systemDefault)
        services.routing.setDevice(missing, for: playerID)
        try await Task.sleep(for: .seconds(1))
        note("without its device")
        heard = await atSecond.listenForTone()
        Report.check(heard.left.isTone(1000) && abs(heard.left.peak - 0.25) < 0.02, "a boosted app plays at 100% while its device is missing (\(heard))")
        services.routing.setFallback(.silence)
        atFirst.reset()
        services.routing.setDevice(missing, for: playerID)
        try await Task.sleep(for: .milliseconds(500))
        let firstSilent = await atFirst.listen(), secondSilent = await atSecond.listen()
        Report.check(firstSilent.isSilent && secondSilent.isSilent, "with silence as the fallback, a missing device means no sound anywhere")

        atSecond.reset()
        services.routing.setDevice(first, for: playerID)
        let delay = await atFirst.waitForSound(timeout: 5)
        try await Task.sleep(for: .milliseconds(300))
        note("with its device")
        heard = await atFirst.listenForTone()
        Report.check(heard.left.isTone(1000) && abs(heard.left.peak - 0.375) < 0.03, "with its boost back (\(heard))")
        Report.check(delay.map { $0 < 2 } ?? false, "it plays as soon as there's a device (\(delay.map { "\($0) s" } ?? "never"))")
        Report.check(atSecond.peakSinceReset == 0, "without a sound on the default output in between (\(atSecond.peakSinceReset))")
    }

    // MARK: Volume of a device without one

    /// The loopback devices do have a volume, so this goes straight to what AudioRouter does for the
    /// ones that don't. Nobody has set the app up.
    @MainActor static func deviceVolume(on device: OutputDevice) async throws {
        Report.section("A device turned down by AudioRouter")
        try SystemAudioObject.setDefaultOutputDevice(device.objectID)
        let store = AppPreferenceStore(defaults: UserDefaults(suiteName: "dev.raidr.audiorouter.routecheck.preferences")!)
        store.save([:])
        let routing = RoutingManager(store: store), processes = AudioProcessStore()
        defer { routing.shutDown() }
        func set(_ volume: SoftwareVolume) {
            routing.update(devices: OutputDevice.listAll(), defaultDeviceUID: device.uid, deviceGains: volume.gain == 1 ? [:] : [device.uid: volume.gain])
        }
        set(SoftwareVolume())
        processes.start()
        let subscription = processes.$processes.sink { routing.update(processes: $0) }
        defer { subscription.cancel() }
        let recorder = try Recorder(device)
        let player = try await launchPlayer()
        _ = try await playerProcess()
        try await Task.sleep(for: .seconds(1))

        let original = await recorder.listenForTone()
        Report.check(original.left.isTone(1000) && original.right.isTone(500) && routing.meterSample(for: playerID) == nil, "at 100% it plays without a route (\(original))")

        set(SoftwareVolume(volume: 0.5))
        try await Task.sleep(for: .seconds(2))
        var heard = await recorder.listenForTone()
        let decibels = 20 * log10(heard.left.peak / original.left.peak)
        Report.check(heard.left.isTone(1000) && heard.right.isTone(500) && abs(decibels + 12) < 0.5, "at 50% it's 12 dB quieter (\(decibels) dB, \(heard))")
        Report.check(routing.meterSample(for: playerID) != nil, "through a route")

        set(SoftwareVolume(volume: 0.5, isMuted: true))
        try await Task.sleep(for: .milliseconds(500))
        heard = await recorder.listen()
        Report.check(heard.isSilent, "muted, it's silent (\(heard))")

        set(SoftwareVolume())
        try await Task.sleep(for: .seconds(RoutingManager.dragPause + 1))
        Report.check(routing.meterSample(for: playerID) == nil, "back at 100%, the route is gone")
        heard = await recorder.listenForTone()
        Report.check(heard.left.isTone(1000) && heard.right.isTone(500) && abs(heard.left.peak - original.left.peak) < 0.005 && abs(heard.right.peak - original.right.peak) < 0.005,
                     "and it sounds the same as before (\(heard))")
        try await quit(player)
    }

    // MARK: Equalizer

    /// The player's tones, 1 kHz on the left and 500 Hz on the right, are the centres of two bands.
    @MainActor static func equalizer(on device: OutputDevice) async throws {
        Report.section("Equalizer")
        try SystemAudioObject.setDefaultOutputDevice(device.objectID)
        let store = AppPreferenceStore(defaults: UserDefaults(suiteName: "dev.raidr.audiorouter.routecheck.preferences")!)
        store.save([:])
        let services = AppServices(routing: RoutingManager(store: store))
        services.start()
        defer { services.routing.shutDown() }
        let routing = services.routing
        let recorder = try Recorder(device), monitor = try Monitor(device)
        let player = try await launchPlayer()
        defer { player.terminate() }
        _ = try await playerProcess()
        try await Task.sleep(for: .seconds(1))

        func isSame(_ heard: Recorder.Heard, as original: Recorder.Heard) -> Bool {
            heard.left.isTone(1000) && heard.right.isTone(500)
                && abs(heard.left.peak - original.left.peak) < 0.005 && abs(heard.right.peak - original.right.peak) < 0.005
        }
        func decibels(_ gains: [Float], at frequency: Double) -> Double {
            zip(EqualizerSettings.frequencies, gains).reduce(0) {
                $0 + BandFilter(frequency: $1.0, gain: Double($1.1), sampleRate: device.format.sampleRate).response(at: frequency, sampleRate: device.format.sampleRate)
            }
        }
        func gains(_ bands: [Int: Float]) -> [Float] { EqualizerSettings.flat.indices.map { bands[$0] ?? 0 } }

        let original = await recorder.listenForTone()
        Report.check(original.left.isTone(1000) && original.right.isTone(500) && routing.meterSample(for: playerID) == nil, "without equalizer it plays without a route (\(original))")
        routing.setEqualizer(EqualizerSettings(.flat), for: playerID)
        try await Task.sleep(for: .seconds(1))
        var heard = await recorder.listenForTone()
        Report.check(isSame(heard, as: original) && routing.meterSample(for: playerID) == nil, "on but flat, it still does, and sounds the same (\(heard))")

        for (name, bands) in [("1 kHz up 6 dB", [5: 6]), ("1 kHz down 12 dB", [5: -12]), ("500 Hz up 6 dB", [4: 6]), ("1 kHz down and 500 Hz up", [5: -6, 4: 6])] as [(String, [Int: Float])] {
            routing.setEqualizer(EqualizerSettings(isEnabled: true, gains: gains(bands)), for: playerID)
            try await Task.sleep(for: .seconds(1))
            heard = await recorder.listenForTone()
            let left = 20 * log10(Double(heard.left.peak / original.left.peak)), right = 20 * log10(Double(heard.right.peak / original.right.peak))
            let expected = (left: decibels(gains(bands), at: 1000), right: decibels(gains(bands), at: 500))
            Report.check(heard.left.isTone(1000) && heard.right.isTone(500) && abs(left - expected.left) < 0.5 && abs(right - expected.right) < 0.5,
                         String(format: "%@: 1 kHz changes %.2f dB (%.2f expected) and 500 Hz %.2f (%.2f)", name, left, expected.left, right, expected.right))
        }
        Report.check(routing.meterSample(for: playerID) != nil, "through a route")

        // Every preset, and a band dragged up and down, without a click. The virtual machine cuts the
        // sound by itself now and then, so as with the tones, only then it's done again.
        let presets = EqualizerPreset.allCases.filter { $0 != .flat } + [.flat]
        let loudest = (presets.map(\.gains) + [gains([5: 6])]).flatMap { gains in [1000.0, 500].map { decibels(gains, at: $0) } }.max()!
        let limit = max(original.left.peak, original.right.peak) * Float(pow(10, loudest / 20)) * 1.1
        var changes = Monitor.Heard()
        for attempt in 0..<4 {
            routing.setEqualizer(EqualizerSettings(.flat), for: playerID)
            try await Task.sleep(for: .milliseconds(300))
            monitor.restart()
            for preset in presets {
                routing.setEqualizer(EqualizerSettings(preset), for: playerID)
                try await Task.sleep(for: .milliseconds(300))
            }
            for gain in Array(stride(from: Float(0), through: 6, by: 0.5)) + Array(stride(from: Float(6), through: 0, by: -0.5)) {
                routing.setEqualizer(EqualizerSettings(isEnabled: true, gains: gains([5: gain])), for: playerID)
                try await Task.sleep(for: .milliseconds(15))
            }
            try await Task.sleep(for: .milliseconds(500))
            changes = monitor.heard
            guard !changes.cuts.isEmpty || changes.missed > 0, attempt < 3 else { break }
            Report.repeats += 1
            Report.note("changing the presets again, the sound was cut (\(changes))")
        }
        Report.check(changes.cuts.isEmpty && changes.missed == 0 && changes.lastSound > 0.95, "changing presets and dragging a band never cuts or clicks (\(changes))")
        Report.check(changes.peak < limit, "nor goes over the loudest of them (\(changes.peak) of \(limit))")

        // Some 14 dB over a tone at a quarter of full scale: 1.25 without the limiter.
        let loud = gains([4: 12, 5: 12])
        monitor.restart()
        routing.setEqualizer(EqualizerSettings(isEnabled: true, gains: loud), for: playerID)
        try await Task.sleep(for: .seconds(1.5))
        let limited = monitor.heard
        Report.check(Double(original.left.peak) * pow(10, decibels(loud, at: 1000) / 20) > 1.1 && limited.peak <= 1.0001 && limited.lastPeak > 0.9,
                     "a boost over full scale is turned down, not clipped by the device (\(limited.peak))")

        var off = EqualizerSettings(.bass)
        off.isEnabled = false
        routing.setEqualizer(off, for: playerID)
        try await Task.sleep(for: .seconds(2)) // The limiter lets go little by little.
        heard = await recorder.listenForTone()
        Report.check(isSame(heard, as: original), "turned off, it sounds the same as without a route at once (\(heard))")
        kill(player.processIdentifier, SIGUSR1)
        try await Task.sleep(for: .seconds(2))
        kill(player.processIdentifier, SIGUSR2)
        try await Task.sleep(for: .seconds(2))
        heard = await recorder.listenForTone()
        Report.check(isSame(heard, as: original) && routing.meterSample(for: playerID) == nil, "and after a pause, macOS plays it by itself again (\(heard))")
        try await quit(player)
    }

    // MARK: Changes while it plays

    /// Nothing here is measured twice. At half volume, anything over it is macOS playing the app.
    @MainActor static func transitions(first: OutputDevice, second: OutputDevice) async throws {
        Report.section("Changes while it plays, listening all the time")
        try SystemAudioObject.setDefaultOutputDevice(first.objectID)
        let defaults = UserDefaults(suiteName: "dev.raidr.audiorouter.routecheck.preferences")!
        let store = AppPreferenceStore(defaults: defaults)
        store.save([:])
        store.saveFallback(.silence)
        let services = AppServices(routing: RoutingManager(store: store))
        services.start()
        defer { services.routing.shutDown() }
        let atFirst = try Monitor(first), atSecond = try Monitor(second)
        var player = try await launchPlayer()
        _ = try await playerProcess()
        try await Task.sleep(for: .seconds(2))

        /// Listens from just before the change until it should be over. A tap that loses its place
        /// meanwhile gets a few seconds more, to see it repaired, but it's all one measurement.
        func change(_ name: String, seconds: Double = 2, first expectedFirst: Float = 0, second expectedSecond: Float = 0,
                    _ action: () throws -> Void) async throws -> (first: Monitor.Heard, second: Monitor.Heard) {
            func isRight(_ monitor: Monitor, _ level: Float) -> Bool {
                let heard = monitor.heard
                return level == 0 ? heard.lastPeak == 0 : heard.lastSound > 0.95 && abs(heard.lastPeak - level) < level * 0.2
            }
            atFirst.restart()
            atSecond.restart()
            try action()
            try await Task.sleep(for: .seconds(seconds))
            var extra = 0.0
            while extra < 4, !isRight(atFirst, expectedFirst) || !isRight(atSecond, expectedSecond) {
                try await Task.sleep(for: .milliseconds(500))
                extra += 0.5
            }
            let heard = (atFirst.heard, atSecond.heard)
            Report.note("\(name)\(extra > 0 ? ", which took \(extra) s more" : ""): \(first.name) \(heard.0); \(second.name) \(heard.1)")
            Report.check(isRight(atFirst, expectedFirst) && isRight(atSecond, expectedSecond), "\(name): it ends as it should, without holes")
            return heard
        }

        var heard = try await change("choosing a device", second: 0.25) {
            services.routing.setDevice(second, for: playerID)
        }
        Report.check(heard.first.end < 0.5, "the original device goes quiet as soon as it's routed (\(heard.first.end) s)")

        _ = try await change("half volume", second: 0.125) { services.routing.setVolume(0.5, for: playerID) }
        heard = try await change("leaving it alone", second: 0.125) {}
        Report.check(heard.first.peak == 0 && heard.second.peak < full, "it stays at half volume, and leaks nothing")

        heard = try await change("muting") { services.routing.toggleMute(for: playerID) }
        Report.check(heard.first.peak == 0 && heard.second.end < 0.3 && heard.second.peak < full, "muting is silent in \(heard.second.end) s, and leaks nothing")
        heard = try await change("unmuting", second: 0.125) { services.routing.toggleMute(for: playerID) }
        Report.check(heard.first.peak == 0 && heard.second.peak < full && heard.second.start < 0.3, "unmuting is heard in \(heard.second.start) s, and leaks nothing")

        heard = try await change("changing the default output", seconds: 3, second: 0.125) { try SystemAudioObject.setDefaultOutputDevice(second.objectID) }
        Report.check(heard.first.peak == 0 && heard.second.peak < full, "a new default output, the one it was routed to, changes nothing")
        heard = try await change("changing it back", seconds: 3, second: 0.125) { try SystemAudioObject.setDefaultOutputDevice(first.objectID) }
        Report.check(heard.first.peak == 0 && heard.second.peak < full, "nor does changing it back")

        heard = try await change("changing the device", first: 0.125) { services.routing.setDevice(first, for: playerID) }
        Report.check(heard.first.peak < full && heard.second.end < 0.5 && heard.second.peak < full, "from one device to the other, never at full volume")

        let missing = OutputDevice(objectID: .unknown, uid: "not-connected", name: "Not connected", transportType: 0)
        heard = try await change("without its device") { services.routing.setDevice(missing, for: playerID) }
        Report.check(heard.first.end < 0.5 && heard.first.peak < full && heard.second.peak == 0, "without its device it's silent in \(heard.first.end) s, never at full volume")
        heard = try await change("with its device", second: 0.125) { services.routing.setDevice(second, for: playerID) }
        Report.check(heard.first.peak == 0 && heard.second.peak < full, "and with it, it's only heard there")

        // macOS plays the app until AudioRouter knows about it, and there's no way to be earlier.
        for _ in 0..<3 {
            try await quit(player)
            try await Task.sleep(for: .seconds(1))
            let opened = Task { @MainActor in try await launchPlayer() }
            heard = try await change("opening the app", seconds: 3, second: 0.125) {}
            player = try await opened.value
            Report.check(heard.first.sound < 0.2 && heard.second.peak < full, "a routed app that opens is heard on the default output for \(heard.first.sound) s")
        }
        try await quit(player)
    }

    /// The player's own peak is 0.25, and half volume 0.125. Around a cut, macOS's resampling goes
    /// up to a tenth over.
    static let full: Float = 0.17

    /// The tap is real, and silences the app. The device never asks for audio.
    @MainActor final class StuckRoute: AppRoute {
        private let route: ProcessRouter
        private(set) var isRunning = false
        init(_ route: ProcessRouter) { self.route = route }
        var gain: Float { get { route.gain } set { route.gain = newValue } }
        var equalizerGains: [Float] { get { route.equalizerGains } set { route.equalizerGains = newValue } }
        var level: Float { 0 }
        var callbackCount: UInt32 { 0 }
        var cutCount: UInt32 { 0 }
        var isSilent: Bool { false }
        var holeCheckCount: UInt32 { 0 }
        var scatteredHoleCount: UInt32 { 0 }
        var soundCount: UInt32 { 0 }
        func start() { isRunning = true }
        func suspend() { isRunning = false }
        func stop() { isRunning = false; route.stop() }
    }

    @MainActor final class Faults {
        var stuckDevices = false
        var devices = false
        var silences = 0
        var failedSilences = 0
        var routes = 0
        weak var last: (any AppRoute)?
        var state: String {
            guard let last else { return "no route" }
            return "running \(last.isRunning), \(last.callbackCount) callbacks, \(last.cutCount) cuts, silent \(last.isSilent), level \(last.level)"
        }
        func route(_ process: AudioProcess, _ device: OutputDevice?, _ source: OutputDevice?, _ gain: Float, _ startsAtOnce: Bool) throws -> any AppRoute {
            if device != nil, devices { throw CoreAudioError.osStatus("on purpose", -1) }
            if device == nil, silences > 0 {
                silences -= 1
                failedSilences += 1
                throw CoreAudioError.osStatus("on purpose", -1)
            }
            routes += 1
            let route = try ProcessRouter(process: process, outputDevice: device, source: source, gain: gain, startsAtOnce: startsAtOnce)
            if device != nil, stuckDevices {
                let stuck = StuckRoute(route)
                last = stuck
                return stuck
            }
            last = route
            return route
        }
    }

    /// The device can't be used and neither can the route that only silences the app, some times.
    @MainActor static func whenNothingWorks(first: OutputDevice, second: OutputDevice) async throws {
        Report.section("When neither the device nor silencing work")
        try SystemAudioObject.setDefaultOutputDevice(first.objectID)
        let defaults = UserDefaults(suiteName: "dev.raidr.audiorouter.routecheck.preferences")!
        let store = AppPreferenceStore(defaults: defaults)
        store.saveFallback(.systemDefault)
        let atFirst = try Monitor(first), atSecond = try Monitor(second)
        let player = try await launchPlayer()
        _ = try await playerProcess()
        func start(_ faults: Faults, _ preference: AppPreference) -> AppServices {
            store.save([playerID: preference])
            let services = AppServices(routing: RoutingManager(store: store, makeRoute: { try faults.route($0, $1, $2, $3, $4) }))
            services.start()
            return services
        }

        // A muted app that is already playing when AudioRouter starts: nothing holds it back yet.
        for (failures, delay) in [(0, 0), (1, 0), (2, 0.1), (3, 0.35), (4, 0.85)] {
            try await Task.sleep(for: .seconds(1))
            let faults = Faults()
            faults.devices = true
            faults.silences = failures
            atFirst.restart()
            atSecond.restart()
            let services = start(faults, AppPreference(deviceUID: second.uid, deviceName: second.name, isMuted: true))
            try await Task.sleep(for: .seconds(delay + 2))
            let (heard, other) = (atFirst.heard, atSecond.heard)
            services.routing.shutDown()
            Report.check(faults.failedSilences == failures && heard.end < delay + 0.5 && other.peak == 0,
                         "silencing fails \(failures) times: \(heard.end) s until it's quiet, \(delay) of them waiting")
        }

        // With a route from before, there's something to hold it back.
        let faults = Faults()
        let services = start(faults, AppPreference(deviceUID: second.uid, deviceName: second.name, volume: 0.5))
        defer { services.routing.shutDown() }
        try await Task.sleep(for: .seconds(2))
        faults.devices = true
        faults.silences = .max
        atFirst.restart()
        atSecond.restart()
        services.routing.setDevice(first, for: playerID)
        try await Task.sleep(for: .seconds(4))
        var heard = atFirst.heard
        Report.check(heard.peak == 0 && atSecond.heard.end < 0.5, "changing to a broken device, and silencing failing \(faults.failedSilences) times, leaks nothing (\(heard))")
        faults.devices = false
        faults.silences = 0
        for _ in 0..<120 where atFirst.heard.peak == 0 { try await Task.sleep(for: .milliseconds(100)) }
        try await Task.sleep(for: .seconds(1))
        heard = atFirst.heard
        Report.check(heard.peak > 0.1 && heard.peak < full, "and it plays there by itself when it works again, never at full volume (\(heard))")
        try await quit(player)
    }

    // MARK: Starting without a sound

    /// Apple says that a device with a tap can wait for the first audio, but not whether silence
    /// counts. If a repair is to tell a broken device from a quiet or frozen app, the device has to
    /// start in both cases when it's told not to wait.
    @MainActor static func startingWithoutSound(first: OutputDevice, second: OutputDevice) async throws {
        Report.section("Starting without a sound")
        try SystemAudioObject.setDefaultOutputDevice(first.objectID)
        let atFirst = try Monitor(first)
        let player = try await launchPlayer()
        let process = try await playerProcess()
        func callbacks(startsAtOnce: Bool) async throws -> UInt32 {
            let route = try ProcessRouter(process: process, outputDevice: second, gain: 1, startsAtOnce: startsAtOnce)
            defer { route.stop() }
            try route.start()
            try await Task.sleep(for: .seconds(1.5))
            return route.callbackCount
        }
        func measure(_ app: String) async throws {
            let waiting = try await callbacks(startsAtOnce: false), atOnce = try await callbacks(startsAtOnce: true)
            Report.notice("\(app), callbacks in 1.5 s: \(waiting) if the device waits for a sound, \(atOnce) if it starts at once")
            Report.check(atOnce > 100, "\(app): the device starts at once")
        }
        try await measure("app playing")
        kill(player.processIdentifier, SIGHUP)
        try await Task.sleep(for: .seconds(1))
        atFirst.restart()
        try await measure("app playing silence")
        let freezing = Task { @MainActor in try await freeze("\(player.processIdentifier)", for: 5) {} }
        try await Task.sleep(for: .milliseconds(500))
        try await measure("app frozen")
        try await freezing.value
        Report.check(atFirst.heard.peak == 0, "and nothing is heard on the default output (\(atFirst.heard))")
        try await quit(player)
    }

    // MARK: Freezes

    /// On macOS 26 a tap can lose its place when the app or the audio server freezes, and then it
    /// delivers silence, or bits of sound, for as long as the route lasts. Without a route the
    /// app plays on as if nothing had happened.
    @MainActor static func freezes(first: OutputDevice, second: OutputDevice) async throws {
        Report.section("After a freeze")
        let (faults, services) = try startAtFullVolume(first: first, second: second)
        defer { services.routing.shutDown() }
        let atFirst = try Monitor(first), atSecond = try Monitor(second)
        let player = try await launchPlayer()
        let app = ("the app", "\(player.processIdentifier)"), server = ("the audio server", "$(pgrep -x coreaudiod)")
        // While the app is frozen its new taps don't get a sound either, and they can lose their
        // place when it comes back. The next attempt is 5 s after the first one, and then 10 twice.
        // At some 50 ms it isn't mute: it's left with a hole in every buffer.
        let short = Array(repeating: [(app, 0.1, 6.0), (server, 0.1, 6.0), (app, 0.06, 6.0), (server, 0.05, 6.0)], count: 3).joined()
        for ((name, target), duration, limit) in short + [(app, 1, 8), (app, 3, 8), (app, 10, 13)] {
            try await Task.sleep(for: .seconds(2))
            let routes = faults.routes
            atFirst.restart()
            atSecond.restart()
            var hasFailed = false
            func look() { if case .failed = services.routing.states[playerID] { hasFailed = true } }
            try await freeze(target, for: duration, look)
            let frozen = services.routing.states[playerID]
            // Up to a second until it's noticed, and half of silence to be sure. With a hole in every
            // buffer it's playing already, but not right until there's a second without cuts.
            var after = 0.0
            repeat {
                try await Task.sleep(for: .milliseconds(500))
                after += 0.5
                look()
            } while after < limit && !(after >= 2 && atSecond.heard.isPlaying(0.25) && atSecond.heard.sinceLastCut >= 1)
            let heard = atSecond.heard
            Report.note("the route: \(faults.state); at the end of the freeze: \(frozen.map { "\($0)" } ?? "no state")")
            Report.check(heard.isPlaying(0.25) && atFirst.heard.peak == 0,
                         "\(name) froze for \(duration) s: right again after at most \(after) s, with \(faults.routes - routes) new routes, and nothing on the default output (\(heard))")
            let isClean = try await isClean(atSecond, 0.25)
            Report.check(isClean, "with a whole second without cuts")
            Report.check(!hasFailed && services.routing.states[playerID] == .active(deviceUID: second.uid), "and the device was never taken for broken")
            if duration >= 10, RoutingManager.tapsLoseTheirPlace {
                Report.check(frozen == .waitingForSound, "while it was frozen it didn't say that it was playing")
            }
        }
        try await quit(player)
    }

    /// At 100%, and with the system default as the fallback, giving up on the route plays the app
    /// on the default output: any leak is heard.
    @MainActor static func startAtFullVolume(first: OutputDevice, second: OutputDevice) throws -> (Faults, AppServices) {
        try SystemAudioObject.setDefaultOutputDevice(first.objectID)
        let store = AppPreferenceStore(defaults: UserDefaults(suiteName: "dev.raidr.audiorouter.routecheck.preferences")!)
        store.save([playerID: AppPreference(deviceUID: second.uid, deviceName: second.name)])
        store.saveFallback(.systemDefault)
        let faults = Faults()
        let services = AppServices(routing: RoutingManager(store: store, makeRoute: { try faults.route($0, $1, $2, $3, $4) }))
        services.start()
        return (faults, services)
    }

    /// Sound that comes back in pieces never has a clean second. The machine's own cuts are rare.
    @MainActor static func isClean(_ monitor: Monitor, _ level: Float) async throws -> Bool {
        for _ in 0..<4 {
            monitor.restart()
            try await Task.sleep(for: .seconds(1.1))
            let heard = monitor.heard
            if heard.isPlaying(level), heard.cuts.isEmpty { return true }
            Report.note("listening again: \(heard)")
        }
        return false
    }

    /// Stops a process for a while, looking at what happens meanwhile.
    @MainActor static func freeze(_ pid: String, for duration: Double, _ look: () -> Void) async throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["/bin/sh", "-c", "pid=\(pid); kill -STOP $pid; sleep \(duration); kill -CONT $pid"]
        try process.run()
        while process.isRunning {
            try await Task.sleep(for: .milliseconds(20))
            look()
        }
    }

    // MARK: Digital silence

    /// Many players keep their output open for a while after pausing, and play zeros. From here
    /// that's the same as a tap that lost its place.
    @MainActor static func digitalSilence(first: OutputDevice, second: OutputDevice) async throws {
        Report.section("15 s of digital silence")
        let (faults, services) = try startAtFullVolume(first: first, second: second)
        defer { services.routing.shutDown() }
        let atFirst = try Monitor(first), atSecond = try Monitor(second)
        let player = try await launchPlayer()
        try await Task.sleep(for: .seconds(3))
        for (name, signal) in [("stopping dead", SIGHUP), ("fading out", SIGWINCH)] {
            let routes = faults.routes
            atFirst.restart()
            atSecond.restart()
            var states: [String] = [], hasFailed = false
            func look(for duration: Double) async throws {
                for _ in 0..<Int(duration * 10) {
                    let state = services.routing.states[playerID].map { "\($0)" } ?? "no state"
                    if state != states.last { states.append(state) }
                    if case .failed = services.routing.states[playerID] { hasFailed = true }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            kill(player.processIdentifier, signal)
            try await look(for: 15)
            let silent = atSecond.heard
            // The last route was made during the silence: were there callbacks, silence would be enough to start it.
            Report.note("\(name): \(faults.routes - routes) new routes, the last one \(faults.state), playing \(services.processStore.processes.first { $0.id == playerID }?.isRunningAudio ?? false)")
            Report.check(silent.end < 0.5 && atFirst.heard.peak == 0, "\(name): silent everywhere from \(silent.end) s on")
            if RoutingManager.tapsLoseTheirPlace {
                Report.check(services.routing.states[playerID] == .waitingForSound, "and it doesn't say that it's playing")
            }

            atSecond.restart()
            kill(player.processIdentifier, signal)
            try await look(for: 3)
            let heard = atSecond.heard
            Report.check(heard.start < 0.5 && heard.isPlaying(0.25) && atFirst.heard.peak == 0,
                         "it's heard again after \(heard.start) s, only on its device (\(heard)); on the default output, \(atFirst.heard)")
            let isClean = try await isClean(atSecond, 0.25)
            Report.check(isClean, "with a whole second without cuts")
            Report.check(!hasFailed && services.routing.states[playerID] == .active(deviceUID: second.uid), "and the device was never taken for broken (\(states))")
        }

        // The device breaks during the silence, and the app plays again.
        if RoutingManager.tapsLoseTheirPlace {
            atFirst.restart()
            faults.stuckDevices = true // From the next route on, which is the repair.
            kill(player.processIdentifier, SIGHUP)
            var delay = 0.0, hasFailed = false
            while delay < 15, !hasFailed {
                try await Task.sleep(for: .milliseconds(100))
                delay += 0.1
                if case .failed = services.routing.states[playerID] { hasFailed = true }
            }
            kill(player.processIdentifier, SIGHUP)
            try await Task.sleep(for: .seconds(5))
            if case .failed = services.routing.states[playerID] {} else { hasFailed = false }
            Report.check(hasFailed && atFirst.heard.peak == 0, "a device that breaks during a repair is reported in \(delay) s, and nothing leaks (\(atFirst.heard))")
            faults.stuckDevices = false
            atSecond.restart()
            services.routing.retry(playerID)
            try await Task.sleep(for: .seconds(2))
            Report.check(atSecond.heard.isPlaying(0.25) && atFirst.heard.peak == 0, "trying again plays it on its device, and nothing leaks (\(atSecond.heard))")
        }
        try await quit(player)
    }

    // MARK: A minute

    /// What a minute with a route adds to the machine's own cuts. The limits come from 29 minutes
    /// of real noise: in 28 the route had at most 4 more cuts than the control, in the other one 5,
    /// and the most it was off by was 0.09 s.
    struct Minute {
        enum Verdict { case good, bad, invalid }
        var routeCuts: Int, routeTime: Double
        var controlCuts: Int, controlTime: Double
        var repairs: Int

        var verdict: Verdict {
            // With the machine in that state, nothing can be said about the route.
            guard controlCuts <= 8, controlTime <= 0.5 else { return .invalid }
            // A repair is a silence, which counts as a cut at each end.
            let time = routeTime - 1.5 * Double(repairs)
            return repairs <= 2 && routeCuts - 2 * repairs <= controlCuts + 4 && time <= controlTime + 0.5 + 1e-9 ? .good : .bad
        }

        /// It can be repeated once, whatever the reason.
        static func passes(_ verdicts: [Verdict]) -> Bool { verdicts.count <= 2 && verdicts.last == .good }
    }

    /// The same tone with and without a route, at the same time and in the same machine. Cuts in
    /// both come from the machine.
    @MainActor static func longRun(from original: OutputDevice, to target: OutputDevice) async throws {
        Report.section("A minute, \(original.name) → \(target.name)")
        try SystemAudioObject.setDefaultOutputDevice(original.objectID)
        let defaults = UserDefaults(suiteName: "dev.raidr.audiorouter.routecheck.preferences")!
        let store = AppPreferenceStore(defaults: defaults)
        store.save([playerID: AppPreference(deviceUID: target.uid, deviceName: target.name)])
        let faults = Faults()
        let services = AppServices(routing: RoutingManager(store: store, makeRoute: { try faults.route($0, $1, $2, $3, $4) }))
        services.start()
        defer { services.routing.shutDown() }
        let atOriginal = try Monitor(original), atTarget = try Monitor(target)
        let player = try await launchPlayer(), control = try await launchPlayer("TonePlayer2")
        try await Task.sleep(for: .seconds(3))
        var verdicts: [Minute.Verdict] = []
        repeat {
            atOriginal.restart()
            atTarget.restart()
            let skips = AudioRenderer.skips.count, routes = faults.routes
            try await Task.sleep(for: .seconds(60))
            let without = atOriginal.heard, with = atTarget.heard
            let minute = Minute(routeCuts: with.cuts.count, routeTime: with.cutTime, controlCuts: without.cuts.count, controlTime: without.cutTime, repairs: faults.routes - routes)
            verdicts.append(minute.verdict)
            Report.note("with a route: \(with), route skipped \(AudioRenderer.skips.count &- skips)")
            Report.note("without: \(without)")
            Report.note("the route: \(faults.state)")
            Report.notice("\(original.name) → \(target.name), 60 s: with a route \(with.cuts.count) cuts, \(with.cutTime) s in all; without, \(without.cuts.count) cuts, \(without.cutTime) s; \(minute.repairs) taps made again: \(minute.verdict)")
            // These can't be blamed on the machine, so they are never repeated.
            Report.check(with.peak < 0.3 && without.peak < 0.3, "each is heard only on its own device")
            var extra = 0.0
            while extra < 3, atTarget.heard.lastSound <= 0.95 || atOriginal.heard.lastSound <= 0.95 {
                try await Task.sleep(for: .milliseconds(100))
                extra += 0.1
            }
            Report.check(extra < 3, "both are still playing at the end")
        } while verdicts.last != .good && verdicts.count < 2
        Report.check(Minute.passes(verdicts), "the route adds at most 4 cuts and 0.5 s to the machine's own, besides 2 repairs (\(verdicts))")
        try await quit(player)
        try await quit(control)
    }

    static func assertions() -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "assertions"]
        process.standardOutput = pipe
        try? process.run()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    @MainActor static func launchPlayer(_ name: String = "TonePlayer") async throws -> NSRunningApplication {
        let url = Bundle.main.bundleURL.deletingLastPathComponent().appending(path: "\(name).app")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        return try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    /// Waits for it to be gone. macOS refuses to open an app that is still quitting.
    @MainActor static func quit(_ player: NSRunningApplication) async throws {
        let pid = player.processIdentifier
        player.terminate()
        for _ in 0..<50 where !player.isTerminated { try await Task.sleep(for: .milliseconds(100)) }
        if !player.isTerminated { player.forceTerminate() }
        while pid > 0, kill(pid, 0) == 0 { try await Task.sleep(for: .milliseconds(100)) }
        Report.note("player quit: \(player.isTerminated)")
    }

    @MainActor static func playerProcess() async throws -> AudioProcess {
        let store = AudioProcessStore()
        for _ in 0..<50 {
            store.refresh()
            if let process = store.processes.first(where: { $0.id == playerID && $0.isRunningAudio }) { return process }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CoreAudioError.noResponse
    }
}

@MainActor
enum Report {
    private static var failures = 0
    /// Measurements that were made again because the sound was cut.
    static var repeats = 0
    private static let file: FileHandle? = {
        let path = ProcessInfo.processInfo.environment["AR_REPORT"] ?? "/tmp/route-check.txt"
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)
    }()

    private static func write(_ line: String) { file?.write(Data((line + "\n").utf8)) }
    static func section(_ name: String) { write("\n## \(name)") }
    static func note(_ text: String) { write("- \(text)") }
    /// Also shown on the run's page on GitHub, even if everything passes.
    static func notice(_ text: String) { write("- NOTICE \(text)") }
    static func fail(_ text: String) { check(false, text) }
    static func check(_ passed: Bool, _ text: String) {
        if !passed { failures += 1 }
        write("- \(passed ? "PASS" : "FAIL") \(text)")
    }
    static func finish() -> Never {
        write(failures == 0 ? "\nRESULT: PASS" : "\nRESULT: FAIL (\(failures))")
        exit(failures == 0 ? 0 : 1)
    }
}

/// Finds where a tone was cut. In a clean one each sample follows from the two before it, so
/// anything else stands out: silence, sound that comes back, or a piece missing in between.
struct CutDetector {
    struct Cut {
        /// In samples.
        var start: Int
        var end: Int
        var size: Float
    }

    /// The steepest a clean tone gets, resampled by macOS, is far below. The gentlest cut, right
    /// where a 500 Hz tone at half volume crosses zero, is 0.008.
    static let threshold: Float = 0.003
    private let factor: Float
    private let separation: Int
    private var before: Float = 0, last: Float = 0
    private(set) var count = 0
    private(set) var cuts: [Cut] = []
    /// The most a sample was off without being a cut.
    private(set) var noise: Float = 0

    init(frequency: Double, sampleRate: Double) {
        factor = Float(2 * cos(2 * Double.pi * frequency / sampleRate))
        separation = Int(sampleRate / 20) // Closer together than 50 ms, they're the same cut.
    }

    mutating func add(_ sample: Float) {
        defer { (before, last) = (last, sample); count += 1 }
        guard count >= 2 else { return }
        let size = abs(sample - factor * last + before)
        guard size > Self.threshold else { return noise = max(noise, size) }
        if let cut = cuts.last, count - cut.end < separation {
            cuts[cuts.count - 1].end = count
            cuts[cuts.count - 1].size = max(cut.size, size)
        } else {
            cuts.append(Cut(start: count, end: count, size: size))
        }
    }

    /// The cuts of both sides, without counting twice the ones they share.
    static func merged(_ detectors: [CutDetector]) -> [Cut] {
        var result: [Cut] = []
        for cut in detectors.flatMap(\.cuts).sorted(by: { $0.start < $1.start }) {
            if let last = result.last, cut.start - last.end < detectors[0].separation {
                result[result.count - 1].end = max(last.end, cut.end)
                result[result.count - 1].size = max(last.size, cut.size)
            } else {
                result.append(cut)
            }
        }
        return result
    }

    static func describe(_ cuts: [Cut], sampleRate: Double) -> String {
        cuts.prefix(20).map { String(format: "%.1f ms at %.3f s (%.3f)", Double($0.end - $0.start) / sampleRate * 1000, Double($0.start) / sampleRate, $0.size) }
            .joined(separator: ", ") + (cuts.count > 20 ? "…" : "")
    }
}

/// What a loopback device is playing, buffer by buffer.
final class LoopbackInput {
    private let device: OutputDevice
    private var procID: AudioDeviceIOProcID?

    init(_ device: OutputDevice, handler: @escaping (UnsafeMutableAudioBufferListPointer, Float64) -> Void) throws {
        self.device = device
        let block: AudioDeviceIOBlock = { _, input, time, _, _ in
            handler(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)), time.pointee.mSampleTime)
        }
        var status = AudioDeviceCreateIOProcIDWithBlock(&procID, device.objectID, DispatchQueue(label: "loopback", qos: .userInteractive), block)
        guard status == noErr else { throw CoreAudioError.osStatus("recorder", status) }
        status = AudioDeviceStart(device.objectID, procID)
        guard status == noErr else { throw CoreAudioError.osStatus("recorder start", status) }
    }

    deinit {
        if let procID {
            AudioDeviceStop(device.objectID, procID)
            AudioDeviceDestroyIOProcID(device.objectID, procID)
        }
    }

    static func frameCount(_ list: UnsafeMutableAudioBufferListPointer) -> Int {
        list.first.map { Int($0.mDataByteSize) / 4 / max(Int($0.mNumberChannels), 1) } ?? 0
    }
}

/// Listens for as long as needed without keeping the sound, so nothing goes by unnoticed.
final class Monitor: @unchecked Sendable {
    /// Times are in seconds since the last restart.
    struct Heard: CustomStringConvertible {
        var duration = 0.0
        /// How long there was sound, on any channel, and from when to when.
        var sound = 0.0
        var start = 0.0
        var end = 0.0
        var peak: Float = 0
        /// The loudest of the last half second, and how much of it had sound.
        var lastPeak: Float = 0
        var lastSound = 0.0
        var cuts: [CutDetector.Cut] = []
        var noise: Float = 0
        var missed = 0
        var sampleRate = 48_000.0

        /// Still playing at that level, without holes, and never louder. After a cut, macOS's own
        /// resampling goes a little over.
        func isPlaying(_ level: Float) -> Bool {
            abs(lastPeak - level) < level * 0.2 && peak < level * 1.35 && lastSound > 0.95
        }
        var sinceLastCut: Double { duration - Double(cuts.last?.end ?? 0) / sampleRate }
        /// How long the sound was missing or broken. Both tones cross zero together once every 48
        /// samples, which isn't silence.
        var cutTime: Double {
            let broken = cuts.reduce(0) { $0 + Double($1.end - $1.start) } / sampleRate
            return (max(broken, duration - sound * 48 / 47, 0) * 1000).rounded() / 1000
        }
        var description: String {
            guard peak > 0 else { return "silent for \(String(format: "%.2f", duration)) s" }
            return String(format: "peak %.3f, last %.3f (%.0f %%), %.3f s of sound from %.3f to %.3f of %.2f s, noise %.5f, %d cuts", peak, lastPeak, lastSound * 100, sound, start, end, duration, noise, cuts.count)
                + (cuts.isEmpty ? "" : ": " + CutDetector.describe(cuts, sampleRate: sampleRate))
                + (missed == 0 ? "" : ", recorder missed \(missed)")
        }
    }

    private let sampleRate: Double
    private let lock = NSLock()
    private var input: LoopbackInput?
    private var left: CutDetector, right: CutDetector
    private var frames = 0, soundFrames = 0, firstSound = 0, lastSound = 0
    private var peak: Float = 0
    private var recent: [(frames: Int, sound: Int, peak: Float)] = []
    private var nextSampleTime: Float64?
    private var missed = 0

    init(_ device: OutputDevice) throws {
        sampleRate = device.format.sampleRate
        left = CutDetector(frequency: 1000, sampleRate: sampleRate)
        right = CutDetector(frequency: 500, sampleRate: sampleRate)
        input = try LoopbackInput(device) { [weak self] in self?.listen($0, at: $1) }
    }

    func restart() {
        lock.withLock {
            left = CutDetector(frequency: 1000, sampleRate: sampleRate)
            right = CutDetector(frequency: 500, sampleRate: sampleRate)
            (frames, soundFrames, firstSound, lastSound, peak, recent, missed) = (0, 0, 0, 0, 0, [], 0)
        }
    }

    var heard: Heard {
        lock.withLock {
            Heard(duration: Double(frames) / sampleRate, sound: Double(soundFrames) / sampleRate,
                  start: Double(firstSound) / sampleRate, end: Double(lastSound) / sampleRate,
                  peak: peak, lastPeak: recent.map(\.peak).max() ?? 0,
                  lastSound: Double(recent.map(\.sound).reduce(0, +)) / Double(max(1, recent.map(\.frames).reduce(0, +))),
                  cuts: CutDetector.merged([left, right]), noise: max(left.noise, right.noise), missed: missed, sampleRate: sampleRate)
        }
    }

    private func listen(_ list: UnsafeMutableAudioBufferListPointer, at time: Float64) {
        lock.lock()
        defer { lock.unlock() }
        let count = LoopbackInput.frameCount(list)
        if let nextSampleTime, nextSampleTime != time { missed += 1 }
        nextSampleTime = time + Float64(count)
        var loudest: Float = 0
        let soundBefore = soundFrames
        for frame in 0..<count {
            var channel = 0, sample: Float = 0
            for buffer in list {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                let channels = Int(buffer.mNumberChannels)
                for index in 0..<channels {
                    let value = data[frame * channels + index]
                    sample = max(sample, abs(value))
                    if channel == 0 { left.add(value) } else if channel == 1 { right.add(value) }
                    channel += 1
                }
            }
            if sample > 1e-6 {
                if soundFrames == 0 { firstSound = frames + frame }
                soundFrames += 1
                lastSound = frames + frame + 1
            }
            loudest = max(loudest, sample)
        }
        frames += count
        peak = max(peak, loudest)
        recent.append((count, soundFrames - soundBefore, loudest))
        while recent.count > 1, recent.dropFirst().reduce(0, { $0 + $1.frames }) >= Int(sampleRate / 2) { recent.removeFirst() }
    }
}

/// Records what a loopback device is playing.
final class Recorder: @unchecked Sendable {
    struct Channel {
        var peak: Float
        var frequency: Double
        func isTone(_ expected: Double) -> Bool { peak > 0.01 && abs(frequency - expected) < expected * 0.01 }
    }

    struct Heard: CustomStringConvertible {
        var left: Channel
        var right: Channel
        var othersPeak: Float
        /// How far the start of the sound is from a clean tone: the size of the click.
        var entrance: Float
        var cuts: [CutDetector.Cut]
        var sampleRate: Double
        /// Times the device went on without the recorder, or without the route.
        var missed: Int
        var skipped: Int
        var lostBuffers: Bool { missed > 0 || skipped > 0 }
        var wasCut: Bool { lostBuffers || !cuts.isEmpty }
        var isSilent: Bool { left.peak == 0 && right.peak == 0 && othersPeak == 0 }
        var description: String {
            String(format: "L %.0f Hz %.3f, R %.0f Hz %.3f, others %.3f", left.frequency, left.peak, right.frequency, right.peak, othersPeak)
                + (cuts.isEmpty ? "" : ", cuts " + CutDetector.describe(cuts, sampleRate: sampleRate))
                + (missed == 0 ? "" : ", recorder missed \(missed)")
                + (skipped == 0 ? "" : ", route skipped \(skipped)")
        }
    }

    private let device: OutputDevice
    private var input: LoopbackInput?
    private let lock = NSLock()
    private var channels: [[Float]] = []
    private var peak: Float = 0
    private var nextSampleTime: Float64?
    private var missed = 0

    init(_ device: OutputDevice) throws {
        self.device = device
        input = try LoopbackInput(device) { [weak self] in self?.store($0, at: $1) }
    }

    private func store(_ list: UnsafeMutableAudioBufferListPointer, at time: Float64) {
        lock.lock()
        defer { lock.unlock() }
        if let nextSampleTime, nextSampleTime != time { missed += 1 }
        nextSampleTime = time + Float64(LoopbackInput.frameCount(list))
        var first = 0
        for buffer in list {
            let count = Int(buffer.mNumberChannels), frames = Int(buffer.mDataByteSize) / 4 / max(count, 1)
            while channels.count < first + count { channels.append([]) }
            if let data = buffer.mData?.assumingMemoryBound(to: Float.self) {
                for channel in 0..<count {
                    for frame in 0..<frames {
                        let sample = data[frame * count + channel]
                        peak = max(peak, abs(sample))
                        channels[first + channel].append(sample)
                    }
                }
            }
            first += count
        }
    }

    func reset() { lock.withLock { channels = []; peak = 0; missed = 0 } }
    var peakSinceReset: Float { lock.withLock { peak } }

    func listen(seconds: Double = 0.5) async -> Heard {
        reset()
        let skips = AudioRenderer.skips.count
        return await readRecording(after: seconds, startingSkips: skips)
    }

    @MainActor func listenToEntrance(of route: ProcessRouter) async throws -> Heard {
        reset()
        let skips = AudioRenderer.skips.count
        try route.start()
        return await readRecording(after: 0.7, startingSkips: skips)
    }

    private func readRecording(after seconds: Double, startingSkips: UInt32) async -> Heard {
        try? await Task.sleep(for: .seconds(seconds))
        let (recorded, missed) = lock.withLock { (channels, self.missed) }
        let skipped = Int(AudioRenderer.skips.count &- startingSkips)
        func channel(_ index: Int) -> Channel {
            guard index < recorded.count else { return Channel(peak: 0, frequency: 0) }
            let samples = recorded[index]
            var crossings: [Int] = []
            for i in samples.indices.dropFirst() where samples[i - 1] < 0 && samples[i] >= 0 { crossings.append(i) }
            let span = (crossings.last ?? 0) - (crossings.first ?? 0)
            let frequency = span > 0 ? Double(crossings.count - 1) / Double(span) * device.format.sampleRate : 0
            return Channel(peak: samples.map(abs).max() ?? 0, frequency: frequency)
        }
        let left = recorded.first ?? [], right = recorded.dropFirst().first ?? []
        let cuts = CutDetector.merged([(left, 1000.0), (right, 500.0)].map { samples, frequency in
            var detector = CutDetector(frequency: frequency, sampleRate: device.format.sampleRate)
            for sample in samples { detector.add(sample) }
            return detector
        })
        return Heard(left: channel(0), right: channel(1), othersPeak: recorded.dropFirst(2).joined().map(abs).max() ?? 0,
                     entrance: max(entrance(of: 1000, in: left), entrance(of: 500, in: right)), cuts: cuts, sampleRate: device.format.sampleRate,
                     missed: missed, skipped: skipped)
    }

    /// Now and then the virtual machine stalls and cuts the sound for some 10 ms, which spoils the
    /// count of waves. In 1,200 measurements it happened without a route too (4 in 480; with
    /// one, 10 in 720). It can hit the recorder, the player or the route, and then the
    /// loopback device fills in with what it played over a second ago, at the volume it had then.
    /// Only when there was a cut, measure again. It fails if the last measurement has one too, and
    /// so does the whole run after a few repetitions.
    @MainActor func listenForTone() async -> Heard {
        var heard = await listen()
        for _ in 0..<3 where heard.wasCut {
            Report.repeats += 1
            Report.note("measuring again, the sound was cut (\(heard))")
            let others = heard.othersPeak
            heard = await listen()
            if heard.isSilent {
                Report.notice("silent after a cut (\(heard)); waiting up to 3 s for sound to return")
                guard let delay = await waitForSound(timeout: 3) else {
                    Report.fail("sound did not return within 3 s after a cut")
                    heard.othersPeak = others
                    return heard
                }
                Report.note("sound returned after \(String(format: "%.2f", delay)) s; measuring again")
                heard = await listen()
                if heard.isSilent {
                    Report.fail("silent again when measuring after sound returned (\(heard))")
                    heard.othersPeak = others
                    return heard
                }
            }
            heard.othersPeak = max(heard.othersPeak, others) // Sound where there should be none still counts.
        }
        if heard.wasCut { Report.fail("the sound is still cut after 3 retries (\(heard))") }
        return heard
    }

    /// In a clean tone each sample follows from the two before it. Looks at the first 50 ms.
    private func entrance(of frequency: Double, in samples: [Float]) -> Float {
        guard let first = samples.firstIndex(where: { abs($0) > 1e-6 }), first > 0 else { return 0 }
        let factor = Float(2 * cos(2 * Double.pi * frequency / device.format.sampleRate))
        let end = min(samples.count - 1, first + Int(device.format.sampleRate / 20))
        return (first..<max(first, end)).map { abs(samples[$0 + 1] - factor * samples[$0] + samples[$0 - 1]) }.max() ?? 0
    }

    func waitForSound(timeout: Double) async -> Double? {
        reset()
        let clock = ContinuousClock()
        let start = clock.now
        let deadline = start + .seconds(timeout)
        while clock.now < deadline {
            if peakSinceReset > 0.01 {
                let elapsed = start.duration(to: clock.now).components
                return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            }
            do { try await clock.sleep(until: min(deadline, clock.now + .milliseconds(10))) }
            catch { return nil }
        }
        return nil
    }
}
