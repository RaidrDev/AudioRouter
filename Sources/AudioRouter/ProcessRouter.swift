import CoreAudio
import AudioToolbox
import OSLog

private let routerLog = Logger(subsystem: "dev.raidr.audiorouter", category: "ProcessRouter")

/// One app's audio on its way to one output device.
@MainActor
protocol AppRoute: AnyObject {
    var gain: Float { get set }
    /// One gain in dB per band. All at zero leaves the sound exactly as it is.
    var equalizerGains: [Float] { get set }
    /// Peak of the last buffer (0...1-ish), for the level meter.
    var level: Float { get }
    var isRunning: Bool { get }
    /// Callbacks received so far. Stays put if the device stops asking for audio.
    var callbackCount: UInt32 { get }
    /// Times the app's sound has stopped dead so far, and whether it has been silent for a while.
    var cutCount: UInt32 { get }
    var isSilent: Bool { get }
    /// Times it has checked whether every buffer has a hole. If they do, they're already in the cuts.
    var holeCheckCount: UInt32 { get }
    /// Times it has found holes in only some buffers. They're in the cuts too.
    var scatteredHoleCount: UInt32 { get }
    /// Buffers with something audible that have come through it so far.
    var soundCount: UInt32 { get }
    func start() throws
    /// Stops the device but keeps the app silenced, so the Mac can sleep during a pause and
    /// nothing slips out of the default output when playback resumes.
    func suspend()
    func stop()
}

extension AppRoute {
    /// Whether anything audible has come through it yet.
    var hasSounded: Bool { soundCount > 0 }
}

/// Captures an app's audio with a Core Audio process tap and plays it on one physical output
/// device, through a private aggregate device that contains both.
@MainActor
final class ProcessRouter: AppRoute {
    /// Destroys any "AudioRouter-*" aggregate devices left behind by a previous run
    /// that was killed instead of quit cleanly (e.g. during development).
    static func destroyLeakedAggregates() {
        guard let deviceIDs = try? SystemAudioObject.allDevices() else { return }
        for deviceID in deviceIDs {
            guard let name = deviceID.readString(kAudioObjectPropertyName), name.hasPrefix(OutputDevice.aggregatePrefix) else { continue }
            let status = AudioHardwareDestroyAggregateDevice(deviceID)
            routerLog.notice("cleaned up leaked aggregate '\(name, privacy: .public)' (status \(status, privacy: .public))")
        }
    }

    private var tapIDs: [AudioObjectID] = []
    private var aggregateID = AudioObjectID.unknown
    private var ioProcID: AudioDeviceIOProcID?
    private var renderer: AudioRenderer?
    struct DeviceIO {
        private(set) var isRunning = false
        // A later stop may succeed during teardown, but this IOProc is no longer safe to start.
        private var stopError: CoreAudioError?

        mutating func start(_ startDevice: () -> OSStatus) throws {
            if let stopError { throw stopError }
            guard !isRunning else { return }
            let status = startDevice()
            guard status == noErr else { throw CoreAudioError.osStatus("AudioDeviceStart", status) }
            isRunning = true
        }

        mutating func suspend(_ stopDevice: () -> OSStatus) {
            guard isRunning else { return }
            let status = stopDevice()
            guard status == noErr else {
                stopError = .osStatus("AudioDeviceStop", status)
                routerLog.error("AudioDeviceStop failed (OSStatus \(status, privacy: .public))")
                return
            }
            isRunning = false
        }
    }

    private var io = DeviceIO()
    var isRunning: Bool { ioProcID != nil && io.isRunning }

    var gain: Float {
        get { renderer?.gain.float ?? 0 }
        set { renderer?.gain.float = newValue }
    }

    var equalizerGains: [Float] {
        get { renderer?.equalizer.gains ?? EqualizerSettings.flat }
        set { renderer?.equalizer.gains = newValue }
    }

    var level: Float { isRunning ? renderer?.level.float ?? 0 : 0 }
    var callbackCount: UInt32 { renderer?.callbacks.count ?? 0 }
    var cutCount: UInt32 { renderer?.cuts.count ?? 0 }
    var isSilent: Bool { renderer?.isSilent ?? true }
    var holeCheckCount: UInt32 { renderer?.holeChecks.count ?? 0 }
    var scatteredHoleCount: UInt32 { renderer?.scatteredHoles.count ?? 0 }
    var soundCount: UInt32 { renderer?.soundCount ?? 0 }

    /// Creates the tap, which silences the app everywhere else, without starting the device.
    /// Without an output device, silencing is all it does.
    ///
    /// `source` is the device the app itself plays on, when it has more than two channels.
    /// Unless it `startsAtOnce`, the device waits for the app's first sound.
    init(process: AudioProcess, outputDevice: OutputDevice?, source: OutputDevice? = nil, gain: Float, startsAtOnce: Bool = false) throws {
        do {
            try create(process: process, outputDevice: outputDevice, source: source, gain: gain, startsAtOnce: startsAtOnce)
        } catch {
            stop()
            throw error
        }
        routerLog.notice("created route pids=\(process.pids, privacy: .public) '\(process.name, privacy: .private)' -> '\(outputDevice?.name ?? "silence", privacy: .private)' streams=\(outputDevice?.format.streamChannelCounts ?? [], privacy: .public) source=\(source?.format.streamChannelCounts ?? [], privacy: .public)")
    }

    private struct Tap {
        let uuid: UUID
        let format: AudioStreamBasicDescription
    }

    private func createTap(_ description: CATapDescription, for process: AudioProcess) throws -> Tap {
        description.uuid = UUID()
        description.name = OutputDevice.aggregatePrefix + process.id
        description.isPrivate = true
        description.muteBehavior = .muted
        var tapID = AudioObjectID.unknown
        try check(AudioHardwareCreateProcessTap(description, &tapID), "AudioHardwareCreateProcessTap")
        tapIDs.append(tapID)
        return Tap(uuid: description.uuid, format: try tapID.read(
            kAudioTapPropertyFormat, as: AudioStreamBasicDescription(), context: "tapFormat"))
    }

    private func createAggregate(for process: AudioProcess, output: OutputDevice?, taps: [Tap], startsAtOnce: Bool) throws {
        var composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: OutputDevice.aggregatePrefix + process.id,
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: !startsAtOnce,
            kAudioAggregateDeviceTapListKey: taps.map {
                [kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: $0.uuid.uuidString] as [String: Any]
            },
        ]
        if let output {
            composition[kAudioAggregateDeviceMainSubDeviceKey] = output.uid
            composition[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: output.uid]]
        }
        try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregateID), "AudioHardwareCreateAggregateDevice")
    }

    private func create(process: AudioProcess, outputDevice: OutputDevice?, source: OutputDevice?, gain: Float, startsAtOnce: Bool) throws {
        // This one silences the app wherever it plays, now or later.
        let everywhere = try createTap(CATapDescription(stereoMixdownOfProcesses: process.objectIDs), for: process)
        // A tap does nothing until a device includes it, not even silencing. The device doesn't
        // have to run, or to have any output.
        guard let outputDevice else { return try createAggregate(for: process, output: nil, taps: [everywhere], startsAtOnce: startsAtOnce) }
        AudioRenderer.warmUp

        // But its stereo mix comes out too quiet when the app plays on a device with more than
        // two channels: 8 times with 16 (Apple's FB13479345). Then listen to each of that
        // device's streams as they are, and mix them here.
        var taps = [everywhere]
        var mix: [ChannelMix]?
        if let source {
            do {
                let streams = try source.format.streamChannelCounts.indices.map {
                    try createTap(CATapDescription(__processes: process.objectIDs.map { NSNumber(value: $0) }, andDeviceUID: source.uid, withStream: $0), for: process)
                }
                mix = ChannelMix.downmix(
                    channelCount: streams.reduce(0) { $0 + Int($1.format.mChannelsPerFrame) },
                    pair: source.format.stereoPair, labels: source.format.channelLabels)
                taps = streams + taps // The last one is there only to silence. The mix leaves it out.
            } catch {
                routerLog.error("can't tap the source device, using macOS's own mix: \(error, privacy: .public)")
            }
        }

        try createAggregate(for: process, output: outputDevice, taps: taps, startsAtOnce: startsAtOnce)

        let inputStreams = aggregateID.streamChannelCounts(scope: kAudioDevicePropertyScopeInput)
        let layout = try Self.tapLayout(
            tapFormats: taps.map(\.format),
            // Asked again: the device may have changed since it was listed.
            deviceInputStreams: outputDevice.objectID.streamChannelCounts(scope: kAudioDevicePropertyScopeInput),
            aggregateInputStreams: inputStreams)
        try requireFloatOutput()

        let sampleRate = (try? aggregateID.read(kAudioDevicePropertyNominalSampleRate, as: Float64(0), context: "sampleRate"))
            ?? outputDevice.format.sampleRate
        let renderer = AudioRenderer(layout: layout, mix: mix, stereoPair: outputDevice.format.stereoPair, sampleRate: sampleRate, gain: gain)
        self.renderer = renderer

        try check(AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, nil, Self.ioBlock(for: renderer)), "AudioDeviceCreateIOProcIDWithBlock")
        guard ioProcID != nil else { throw CoreAudioError.osStatus("AudioDeviceCreateIOProcIDWithBlock", kAudioHardwareUnspecifiedError) }

        // Turn off the device's own inputs, so routing to a USB headset never opens its mic.
        if layout.firstBuffer > 0 { try enableOnlyTapStreams(layout: layout, streamCount: inputStreams.count) }
    }

    /// The block runs directly on Core Audio's real-time thread (no dispatch queue). Built in a
    /// nonisolated function so it doesn't inherit the main actor, and it holds the renderer
    /// strongly: a `weak` load takes a lock.
    private nonisolated static func ioBlock(for renderer: AudioRenderer) -> AudioDeviceIOBlock {
        { _, input, _, output, outputTime in
            renderer.render(
                input: UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)),
                output: UnsafeMutableAudioBufferListPointer(output),
                outputTime: outputTime.pointee.mSampleTime
            )
        }
    }

    /// The taps' streams come last, after the output device's own inputs. Every stream has to be
    /// accounted for: if one is missing, what looks like the tap could be a microphone.
    nonisolated static func tapLayout(
        tapFormats: [AudioStreamBasicDescription], deviceInputStreams: [Int], aggregateInputStreams: [Int]
    ) throws -> TapLayout {
        let tapStreams = tapFormats.flatMap { format -> [Int] in
            let channels = Int(format.mChannelsPerFrame)
            let isInterleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
            return isInterleaved ? [channels] : Array(repeating: 1, count: channels)
        }
        guard !tapStreams.isEmpty, !tapStreams.contains(0),
              aggregateInputStreams.count == deviceInputStreams.count + tapStreams.count,
              Array(aggregateInputStreams.suffix(tapStreams.count)) == tapStreams
        else {
            throw CoreAudioError.unsupportedFormat("taps \(tapStreams) + device inputs \(deviceInputStreams), but the aggregate has \(aggregateInputStreams)")
        }
        return TapLayout(firstBuffer: deviceInputStreams.count, bufferCount: tapStreams.count, channelCount: tapStreams.reduce(0, +))
    }

    private func requireFloatOutput() throws {
        let streams: [AudioObjectID] = try aggregateID.readArray(
            kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput, elementType: AudioObjectID.self, context: "outputStreams")
        for stream in streams {
            let format: AudioStreamBasicDescription = try stream.read(
                kAudioStreamPropertyVirtualFormat, as: AudioStreamBasicDescription(), context: "streamFormat")
            guard format.mFormatID == kAudioFormatLinearPCM,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mBitsPerChannel == 32
            else { throw CoreAudioError.unsupportedFormat("output stream is not 32-bit float") }
        }
    }

    private func enableOnlyTapStreams(layout: TapLayout, streamCount: Int) throws {
        guard let ioProcID else { return }
        let flagsOffset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
        let size = flagsOffset + streamCount * MemoryLayout<UInt32>.size
        let usage = UnsafeMutableRawPointer.allocate(
            byteCount: max(size, MemoryLayout<AudioHardwareIOProcStreamUsage>.size),
            alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { usage.deallocate() }
        let header = usage.assumingMemoryBound(to: AudioHardwareIOProcStreamUsage.self)
        header.pointee.mIOProc = unsafeBitCast(ioProcID, to: UnsafeMutableRawPointer.self)
        header.pointee.mNumberStreams = UInt32(streamCount)
        for index in 0..<streamCount {
            usage.storeBytes(of: index >= layout.firstBuffer ? 1 : 0, toByteOffset: flagsOffset + index * MemoryLayout<UInt32>.size, as: UInt32.self)
        }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyIOProcStreamUsage, mScope: kAudioDevicePropertyScopeInput, mElement: kAudioObjectPropertyElementMain)
        try check(AudioObjectSetPropertyData(aggregateID, &address, 0, nil, UInt32(size), usage), "IOProcStreamUsage")
    }

    private func check(_ status: OSStatus, _ context: String) throws {
        guard status == noErr else { throw CoreAudioError.osStatus(context, status) }
    }

    func start() throws {
        guard let ioProcID else { return }
        try io.start { AudioDeviceStart(aggregateID, ioProcID) }
    }

    func suspend() {
        guard let ioProcID else { return }
        io.suspend { AudioDeviceStop(aggregateID, ioProcID) }
    }

    func stop() {
        suspend()
        if aggregateID.isValid {
            if let ioProcID { AudioDeviceDestroyIOProcID(aggregateID, ioProcID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        ioProcID = nil
        aggregateID = .unknown
        for tapID in tapIDs { AudioHardwareDestroyProcessTap(tapID) }
        tapIDs = []
    }
}
