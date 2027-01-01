import AudioToolbox

/// The parts of a device's format a route is built around. If any of them changes — a
/// Bluetooth headset switching to call mode, a new sample rate — the route is rebuilt.
struct OutputFormat: Hashable {
    var streamChannelCounts: [Int] = [2]
    var inputStreamCount = 0
    var sampleRate: Double = 48_000
    var stereoPair = StereoPair.standard
    /// What each output channel is for (`kAudioChannelLabel_…`). Empty if the device doesn't say.
    var channelLabels: [AudioChannelLabel] = []

    var channelCount: Int { streamChannelCounts.reduce(0, +) }
}

struct OutputDevice: Identifiable, Hashable {
    let objectID: AudioObjectID
    let uid: String
    let name: String
    let transportType: UInt32
    var format = OutputFormat()

    var id: String { uid }

    /// Use the transport as a fallback for devices with custom names.
    var symbolName: String {
        switch transportType {
        case kAudioDeviceTransportTypeBuiltIn:
            if name.localizedCaseInsensitiveContains("Mac mini") { return "macmini.fill" }
            if name.localizedCaseInsensitiveContains("MacBook") { return "laptopcomputer" }
            return "hifispeaker.fill"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            if name.localizedCaseInsensitiveContains("AirPods Pro") { return "airpodspro" }
            if name.localizedCaseInsensitiveContains("AirPods Max") { return "airpodsmax" }
            if name.localizedCaseInsensitiveContains("AirPods") { return "airpods" }
            return "headphones"
        case kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return "display"
        case kAudioDeviceTransportTypeUSB:
            return "cable.connector"
        case kAudioDeviceTransportTypeAirPlay:
            return "airplayaudio"
        default:
            return "speaker.wave.2.fill"
        }
    }

    /// Name prefix of the private aggregate devices each route creates.
    static let aggregatePrefix = "AudioRouter-"

    static func listAll() -> [OutputDevice] {
        guard let deviceIDs = try? SystemAudioObject.allDevices() else { return [] }
        return deviceIDs.compactMap { deviceID in
            let streams = deviceID.streamChannelCounts(scope: kAudioDevicePropertyScopeOutput)
            guard streams.reduce(0, +) > 0,
                  let uid = deviceID.readString(kAudioDevicePropertyDeviceUID),
                  let name = deviceID.readString(kAudioObjectPropertyName),
                  !name.hasPrefix(aggregatePrefix)
            else { return nil }
            return OutputDevice(
                objectID: deviceID,
                uid: uid,
                name: name,
                transportType: (try? deviceID.read(kAudioDevicePropertyTransportType, as: UInt32(0), context: "transportType")) ?? 0,
                format: OutputFormat(
                    streamChannelCounts: streams,
                    inputStreamCount: deviceID.streamChannelCounts(scope: kAudioDevicePropertyScopeInput).count,
                    sampleRate: (try? deviceID.read(kAudioDevicePropertyNominalSampleRate, as: Float64(0), context: "sampleRate")) ?? 48_000,
                    stereoPair: deviceID.preferredStereoPair(),
                    channelLabels: streams.reduce(0, +) > 2 ? deviceID.outputChannelLabels() : []
                )
            )
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func systemDefaultUID() -> String? {
        guard let deviceID = try? SystemAudioObject.defaultOutputDevice(), deviceID.isValid else { return nil }
        return deviceID.readString(kAudioDevicePropertyDeviceUID)
    }

    static func alertUID() -> String? {
        guard let deviceID = try? SystemAudioObject.defaultAlertDevice(), deviceID.isValid else { return nil }
        return deviceID.readString(kAudioDevicePropertyDeviceUID)
    }
}
