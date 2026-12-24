import AppKit
import AVFoundation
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

        try await route(from: sixteen, to: two)
        try await route(from: two, to: sixteen)
        try await wholeApp(defaultDevice: sixteen, target: two)
        try await followingTheDefault(first: two, second: sixteen)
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
        let route = try ProcessRouter(process: process, outputDevice: target, source: original.format.channelCount > 2 ? original : nil, gain: 1)
        defer { route.stop() }
        try await Task.sleep(for: .milliseconds(300))
        heard = await atOriginal.listen()
        Report.check(heard.isSilent, "a prepared route silences the original device before starting (\(heard))")

        try route.start()
        heard = await atTarget.listen(seconds: 0.7)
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

    static func assertions() -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "assertions"]
        process.standardOutput = pipe
        try? process.run()
        return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    }

    @MainActor static func launchPlayer() async throws -> NSRunningApplication {
        let url = Bundle.main.bundleURL.deletingLastPathComponent().appending(path: "TonePlayer.app")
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
    private static let file: FileHandle? = {
        let path = ProcessInfo.processInfo.environment["AR_REPORT"] ?? "/tmp/route-check.txt"
        FileManager.default.createFile(atPath: path, contents: nil)
        return FileHandle(forWritingAtPath: path)
    }()

    private static func write(_ line: String) { file?.write(Data((line + "\n").utf8)) }
    static func section(_ name: String) { write("\n## \(name)") }
    static func note(_ text: String) { write("- \(text)") }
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
        /// Silences in the middle of the sound: when and how long, in milliseconds.
        var gaps: [(at: Double, length: Double)]
        /// Times the device went on without the recorder, or without the route.
        var missed: Int
        var skipped: Int
        var isSilent: Bool { left.peak == 0 && right.peak == 0 && othersPeak == 0 }
        var description: String {
            String(format: "L %.0f Hz %.3f, R %.0f Hz %.3f, others %.3f", left.frequency, left.peak, right.frequency, right.peak, othersPeak)
                + (gaps.isEmpty ? "" : ", gaps " + gaps.map { String(format: "%.1f ms at %.0f ms", $0.length, $0.at) }.joined(separator: ", "))
                + (missed == 0 ? "" : ", recorder missed \(missed)")
                + (skipped == 0 ? "" : ", route skipped \(skipped)")
        }
    }

    private let device: OutputDevice
    private var procID: AudioDeviceIOProcID?
    private let lock = NSLock()
    private var channels: [[Float]] = []
    private var peak: Float = 0
    private var nextSampleTime: Float64?
    private var missed = 0

    init(_ device: OutputDevice) throws {
        self.device = device
        let block: AudioDeviceIOBlock = { [weak self] _, input, time, _, _ in
            self?.store(UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)), at: time.pointee.mSampleTime)
        }
        var status = AudioDeviceCreateIOProcIDWithBlock(&procID, device.objectID, DispatchQueue(label: "recorder"), block)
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

    private func store(_ list: UnsafeMutableAudioBufferListPointer, at time: Float64) {
        lock.lock()
        defer { lock.unlock() }
        if let nextSampleTime, nextSampleTime != time { missed += 1 }
        nextSampleTime = time + Float64(list.first.map { Int($0.mDataByteSize) / 4 / max(Int($0.mNumberChannels), 1) } ?? 0)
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
        try? await Task.sleep(for: .seconds(seconds))
        let (recorded, missed) = lock.withLock { (channels, self.missed) }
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
        return Heard(left: channel(0), right: channel(1), othersPeak: recorded.dropFirst(2).joined().map(abs).max() ?? 0,
                     entrance: max(entrance(of: 1000, in: left), entrance(of: 500, in: right)), gaps: gaps(in: left),
                     missed: missed, skipped: Int(AudioRenderer.skips.count &- skips))
    }

    /// Now and then the virtual machine stalls and cuts the sound for some 10 ms, which spoils the
    /// count of waves. In 1,200 measurements it happened without a route too (4 in 480; with
    /// one, 10 in 720). It can hit the recorder, the player or the route, and then the
    /// loopback device fills in with what it played over a second ago, at the volume it had then.
    /// Only when there was a cut, measure again. If the cuts don't stop, the check fails.
    @MainActor func listenForTone() async -> Heard {
        var heard = await listen()
        for _ in 0..<3 where heard.missed > 0 || heard.skipped > 0 || !heard.gaps.isEmpty {
            Report.note("measuring again, the sound was cut (\(heard))")
            let others = heard.othersPeak
            heard = await listen()
            heard.othersPeak = max(heard.othersPeak, others) // Sound where there should be none still counts.
        }
        return heard
    }

    /// In a clean tone each sample follows from the two before it. Looks at the first 50 ms.
    private func entrance(of frequency: Double, in samples: [Float]) -> Float {
        guard let first = samples.firstIndex(where: { abs($0) > 1e-6 }), first > 0 else { return 0 }
        let factor = Float(2 * cos(2 * Double.pi * frequency / device.format.sampleRate))
        let end = min(samples.count - 1, first + Int(device.format.sampleRate / 20))
        return (first..<max(first, end)).map { abs(samples[$0 + 1] - factor * samples[$0] + samples[$0 - 1]) }.max() ?? 0
    }

    /// The test tones never stay at zero for more than one sample.
    private func gaps(in samples: [Float]) -> [(at: Double, length: Double)] {
        let rate = device.format.sampleRate / 1000
        var gaps: [(Double, Double)] = [], lastSound: Int?
        for (index, sample) in samples.enumerated() where abs(sample) > 1e-6 {
            if let lastSound, index - lastSound > 8 { gaps.append((Double(lastSound) / rate, Double(index - lastSound - 1) / rate)) }
            lastSound = index
        }
        return gaps
    }

    func waitForSound(timeout: Double) async -> Double? {
        reset()
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if peakSinceReset > 0.01 { return Date().timeIntervalSince(start) }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }
}
