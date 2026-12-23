import CoreAudio
import AudioToolbox
import OSLog

private let routerLog = Logger(subsystem: "dev.raidr.audiorouter", category: "ProcessRouter")

/// One app's audio on its way to one output device.
@MainActor
protocol AppRoute: AnyObject {
    var gain: Float { get set }
    /// Peak of the last buffer (0...1-ish), for the level meter.
    var level: Float { get }
    var isRunning: Bool { get }
    /// Callbacks received so far. Stays put if the device stops asking for audio.
    var callbackCount: UInt32 { get }
    func start() throws
    /// Stops the device but keeps the app silenced, so the Mac can sleep during a pause and
    /// nothing slips out of the default output when playback resumes.
    func suspend()
    func stop()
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

    private var tapID = AudioObjectID.unknown
    private var aggregateID = AudioObjectID.unknown
    private var ioProcID: AudioDeviceIOProcID?
    private var renderer: AudioRenderer?
    private(set) var isRunning = false

    var gain: Float {
        get { renderer?.gain.float ?? 0 }
        set { renderer?.gain.float = newValue }
    }

    var level: Float { isRunning ? renderer?.level.float ?? 0 : 0 }
    var callbackCount: UInt32 { renderer?.callbacks.count ?? 0 }

    /// Creates the tap, which silences the app everywhere else, without starting the device.
    /// Without a device there's only the tap: the app stays silent.
    init(process: AudioProcess, outputDevice: OutputDevice?, gain: Float) throws {
        do {
            try create(process: process, outputDevice: outputDevice, gain: gain)
        } catch {
            stop()
            throw error
        }
        routerLog.notice("created route pids=\(process.pids, privacy: .public) '\(process.name, privacy: .public)' -> '\(outputDevice?.name ?? "silence", privacy: .public)' streams=\(outputDevice?.format.streamChannelCounts ?? [], privacy: .public)")
    }

    private func create(process: AudioProcess, outputDevice: OutputDevice?, gain: Float) throws {
        let description = CATapDescription(stereoMixdownOfProcesses: process.objectIDs)
        description.uuid = UUID()
        description.name = OutputDevice.aggregatePrefix + process.id
        description.isPrivate = true
        description.muteBehavior = .muted
        try check(AudioHardwareCreateProcessTap(description, &tapID), "AudioHardwareCreateProcessTap")
        guard let outputDevice else { return }

        let composition: [String: Any] = [
            kAudioAggregateDeviceNameKey: OutputDevice.aggregatePrefix + process.id,
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputDevice.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputDevice.uid]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: description.uuid.uuidString,
            ]],
        ]
        try check(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregateID), "AudioHardwareCreateAggregateDevice")

        let tapFormat: AudioStreamBasicDescription = try tapID.read(
            kAudioTapPropertyFormat, as: AudioStreamBasicDescription(), context: "tapFormat")
        let inputStreams = aggregateID.streamChannelCounts(scope: kAudioDevicePropertyScopeInput)
        let layout = try Self.tapLayout(tapFormat: tapFormat, aggregateInputStreams: inputStreams)
        try requireFloatOutput()

        let sampleRate = (try? aggregateID.read(kAudioDevicePropertyNominalSampleRate, as: Float64(0), context: "sampleRate"))
            ?? outputDevice.format.sampleRate
        let renderer = AudioRenderer(layout: layout, stereoPair: outputDevice.format.stereoPair, sampleRate: sampleRate, gain: gain)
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
        { _, input, _, output, _ in
            renderer.render(
                input: UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input)),
                output: UnsafeMutableAudioBufferListPointer(output)
            )
        }
    }

    /// The tap's streams come last, after any input streams of the output device itself.
    nonisolated static func tapLayout(tapFormat: AudioStreamBasicDescription, aggregateInputStreams: [Int]) throws -> TapLayout {
        let channels = Int(tapFormat.mChannelsPerFrame)
        let isInterleaved = tapFormat.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let bufferCount = isInterleaved ? 1 : channels
        let firstBuffer = aggregateInputStreams.count - bufferCount
        guard channels > 0, firstBuffer >= 0,
              aggregateInputStreams[firstBuffer...].reduce(0, +) == channels
        else {
            throw CoreAudioError.unsupportedFormat("tap has \(channels) channels, aggregate inputs are \(aggregateInputStreams)")
        }
        return TapLayout(firstBuffer: firstBuffer, bufferCount: bufferCount, channelCount: channels)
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
        guard !isRunning, let ioProcID else { return }
        try check(AudioDeviceStart(aggregateID, ioProcID), "AudioDeviceStart")
        isRunning = true
    }

    func suspend() {
        guard isRunning, let ioProcID else { return }
        AudioDeviceStop(aggregateID, ioProcID)
        isRunning = false
    }

    func stop() {
        suspend()
        if aggregateID.isValid {
            if let ioProcID { AudioDeviceDestroyIOProcID(aggregateID, ioProcID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        ioProcID = nil
        aggregateID = .unknown
        if tapID.isValid { AudioHardwareDestroyProcessTap(tapID) }
        tapID = .unknown
    }
}
