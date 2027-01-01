import Foundation
import CoreAudio
import AudioToolbox
import os

enum CoreAudioError: LocalizedError {
    case osStatus(String, OSStatus)
    case unsupportedFormat(String)
    case noResponse

    /// Technical detail, for the log only.
    var logDescription: String {
        switch self {
        case .osStatus(let context, let status): "\(context) failed (OSStatus \(status))"
        case .unsupportedFormat(let detail): "unsupported format: \(detail)"
        case .noResponse: "the device never asked for audio"
        }
    }

    /// What to tell the user: something they can act on.
    var errorDescription: String? {
        switch self {
        case .osStatus(_, let status):
            String(localized: "macOS couldn't open the device (code \(String(status))). Reconnect it or choose another one.")
        case .unsupportedFormat:
            String(localized: "The device uses an audio format AudioRouter doesn't support.")
        case .noResponse:
            String(localized: "The device isn't responding. Reconnect it or choose another one.")
        }
    }
}

extension AudioObjectID {
    static let systemObject = AudioObjectID(kAudioObjectSystemObject)
    static let unknown = kAudioObjectUnknown

    var isValid: Bool { self != .unknown }

    /// Generic fixed-size property read (structs, scalars, CFTypes via bridging).
    func read<T: BitwiseCopyable>(_ selector: AudioObjectPropertySelector,
                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                 element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
                 as defaultValue: T,
                 context: String) throws -> T {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var size = UInt32(MemoryLayout<T>.size)
        var value = defaultValue
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, $0)
        }
        guard status == noErr else { throw CoreAudioError.osStatus(context, status) }
        return value
    }

    /// Generic variable-length array property read.
    func readArray<T: BitwiseCopyable>(_ selector: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                       element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
                       elementType: T.Type,
                       context: String) throws -> [T] {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var size: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size)
        guard status == noErr else { throw CoreAudioError.osStatus("\(context) (size)", status) }
        guard size > 0 else { return [] }

        let count = Int(size) / MemoryLayout<T>.size
        guard count > 0 else { return [] }
        let values = try [T](unsafeUninitializedCapacity: count) { buffer, initialized in
            status = AudioObjectGetPropertyData(self, &address, 0, nil, &size, buffer.baseAddress!)
            guard status == noErr else { throw CoreAudioError.osStatus(context, status) }
            // The list can shrink between asking for its size and reading it.
            initialized = Swift.min(count, Int(size) / MemoryLayout<T>.size)
        }
        return values
    }

    func readString(_ selector: AudioObjectPropertySelector,
                     scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                     element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        var cfValue: Unmanaged<CFString>?
        let status = withUnsafeMutablePointer(to: &cfValue) {
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, $0)
        }
        guard status == noErr else { return nil }
        // Core Audio hands over ownership of the string.
        return cfValue?.takeRetainedValue() as String?
    }

    func readBool(_ selector: AudioObjectPropertySelector,
                   scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Bool {
        (try? read(selector, scope: scope, as: UInt32(0), context: "readBool")) == 1
    }

    func readPID(_ selector: AudioObjectPropertySelector) -> pid_t? {
        try? read(selector, as: pid_t(-1), context: "readPID")
    }

    /// Generic fixed-size property write.
    func write<T: BitwiseCopyable>(_ selector: AudioObjectPropertySelector,
                   scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                   element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
                   value: T,
                   context: String) throws {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        var v = value
        let status = AudioObjectSetPropertyData(self, &address, 0, nil, UInt32(MemoryLayout<T>.size), &v)
        guard status == noErr else { throw CoreAudioError.osStatus(context, status) }
    }

    func hasProperty(_ selector: AudioObjectPropertySelector,
                     scope: AudioObjectPropertyScope,
                     element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        return AudioObjectHasProperty(self, &address)
    }

    func isSettable(_ selector: AudioObjectPropertySelector,
                    scope: AudioObjectPropertyScope,
                    element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        guard AudioObjectHasProperty(self, &address) else { return false }
        var settable = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(self, &address, &settable) == noErr && settable.boolValue
    }

    private func outputVolume(element: AudioObjectPropertyElement) -> Float? {
        try? read(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: element, as: Float(0), context: "outputVolume")
    }

    /// Elements whose volume can be set: the main one when the device has it, otherwise the
    /// channels of its stereo pair. Empty for outputs with no volume, like many HDMI displays.
    func settableVolumeElements() -> [AudioObjectPropertyElement] {
        let scope = kAudioDevicePropertyScopeOutput
        if isSettable(kAudioDevicePropertyVolumeScalar, scope: scope) { return [kAudioObjectPropertyElementMain] }
        let pair = preferredStereoPair()
        return Set([pair.left, pair.right])
            .map { AudioObjectPropertyElement($0 + 1) }
            .sorted()
            .filter { isSettable(kAudioDevicePropertyVolumeScalar, scope: scope, element: $0) }
    }

    /// This device's output volume (0...1), or nil if it has none that can be set.
    func readOutputVolume() -> Float? {
        settableVolumeElements().compactMap { outputVolume(element: $0) }.max()
    }

    /// Sets the output volume (0...1), keeping the left/right balance on devices that only
    /// expose one volume per channel.
    func setOutputVolume(_ value: Float) {
        let elements = settableVolumeElements()
        let current = elements.map { outputVolume(element: $0) ?? 0 }
        for (element, volume) in zip(elements, VolumeBalance.scaled(current, to: value)) {
            try? write(kAudioDevicePropertyVolumeScalar, scope: kAudioDevicePropertyScopeOutput, element: element, value: volume, context: "setOutputVolume")
        }
    }

    /// Whether this output is muted, or nil if the device has no mute control.
    func readOutputMuted() -> Bool? {
        guard isSettable(kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput) else { return nil }
        return (try? read(kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, as: UInt32(0), context: "readOutputMuted")) == 1
    }

    func setOutputMuted(_ muted: Bool) {
        try? write(kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, value: UInt32(muted ? 1 : 0), context: "setOutputMuted")
    }

    /// Channels in each of the device's streams, in the order an IOProc receives them.
    func streamChannelCounts(scope: AudioObjectPropertyScope) -> [Int] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(self, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        return AudioBufferListReader.channelCounts(byteCount: Int(size)) { list in
            AudioObjectGetPropertyData(self, &address, 0, nil, &size, list) == noErr
        }
    }

    /// The channels the device wants stereo content on (zero-based); 1 and 2 unless set.
    func preferredStereoPair() -> StereoPair {
        guard let pair: [UInt32] = try? readArray(
            kAudioDevicePropertyPreferredChannelsForStereo,
            scope: kAudioDevicePropertyScopeOutput,
            elementType: UInt32.self,
            context: "preferredStereoPair"
        ), pair.count == 2, pair[0] > 0, pair[1] > 0 else { return .standard }
        return StereoPair(left: Int(pair[0]) - 1, right: Int(pair[1]) - 1)
    }

    func outputChannelLabels() -> [AudioChannelLabel] {
        guard let bytes: [UInt8] = try? readArray(
            kAudioDevicePropertyPreferredChannelLayout, scope: kAudioDevicePropertyScopeOutput, elementType: UInt8.self, context: "channelLayout")
        else { return [] }
        return ChannelLayoutReader.labels(bytes)
    }
}

enum ChannelLayoutReader {
    /// The labels in an `AudioChannelLayout`, or none if it describes its channels another way.
    static func labels(_ bytes: [UInt8]) -> [AudioChannelLabel] {
        let first = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
        let stride = MemoryLayout<AudioChannelDescription>.stride
        return bytes.withUnsafeBytes { raw in
            guard raw.count >= first,
                  raw.loadUnaligned(as: AudioChannelLayoutTag.self) == kAudioChannelLayoutTag_UseChannelDescriptions
            else { return [] }
            let count = Int(raw.loadUnaligned(fromByteOffset: MemoryLayout<AudioChannelLayout>.offset(of: \.mNumberChannelDescriptions)!, as: UInt32.self))
            guard count <= (raw.count - first) / stride else { return [] }
            return (0..<count).map { raw.loadUnaligned(fromByteOffset: first + $0 * stride, as: AudioChannelLabel.self) }
        }
    }
}

enum VolumeBalance {
    /// Scales per-channel volumes so the loudest reaches `target` and the rest keep their
    /// proportion. Balance can't be recovered from silence, so it starts out centred.
    static func scaled(_ channels: [Float], to target: Float) -> [Float] {
        let target = Swift.max(0, Swift.min(1, target))
        guard let loudest = channels.max(), loudest > 0 else { return channels.map { _ in target } }
        return channels.map { $0 / loudest * target }
    }
}

enum AudioBufferListReader {
    /// Allocates the byte count Core Audio asked for. An `AudioBufferList` value only has room
    /// for one buffer (24 bytes), and a device with two streams needs 40.
    static func channelCounts(byteCount: Int, fill: (UnsafeMutablePointer<AudioBufferList>) -> Bool) -> [Int] {
        let bytes = UnsafeMutableRawPointer.allocate(
            byteCount: max(byteCount, MemoryLayout<AudioBufferList>.size),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { bytes.deallocate() }
        memset(bytes, 0, max(byteCount, MemoryLayout<AudioBufferList>.size))
        let list = bytes.assumingMemoryBound(to: AudioBufferList.self)
        guard fill(list) else { return [] }
        return UnsafeMutableAudioBufferListPointer(list).map { Int($0.mNumberChannels) }
    }
}

/// Keeps a Core Audio property listener registered for as long as it is alive.
///
/// Uses the C function API on purpose. The block one can't be undone from Swift: every call
/// passes a new block object, so removing it finds nothing and it keeps firing forever.
final class PropertyListener {
    private let objectID: AudioObjectID
    private var address: AudioObjectPropertyAddress
    private let id: Int

    init?(_ objectID: AudioObjectID,
          _ selector: AudioObjectPropertySelector,
          scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
          element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain,
          handler: @escaping @MainActor () -> Void) {
        self.objectID = objectID
        address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        id = Self.handlers.withLock { $0.add(handler) }
        guard AudioObjectAddPropertyListener(objectID, &address, Self.callback, UnsafeMutableRawPointer(bitPattern: id)) == noErr else {
            forget()
            return nil
        }
    }

    deinit {
        AudioObjectRemovePropertyListener(objectID, &address, Self.callback, UnsafeMutableRawPointer(bitPattern: id))
        forget()
    }

    private func forget() {
        // Handed out so that whatever it held is freed outside the lock.
        _ = Self.handlers.withLock { [id] in $0.byID.removeValue(forKey: id) }
    }

    /// Core Audio only gets a number to give back, never a pointer: a notification already on
    /// its way when the listener goes finds nobody instead of freed memory.
    private struct Handlers {
        var byID: [Int: @MainActor () -> Void] = [:]
        private var lastID = 0

        mutating func add(_ handler: @escaping @MainActor () -> Void) -> Int {
            lastID += 1
            byID[lastID] = handler
            return lastID
        }
    }

    private static let handlers = OSAllocatedUnfairLock(initialState: Handlers())
    private static let callback: AudioObjectPropertyListenerProc = { _, _, _, context in
        let id = Int(bitPattern: context)
        DispatchQueue.main.async { PropertyListener.handlers.withLock { $0.byID[id] }?() }
        return noErr
    }
}

enum SystemAudioObject {
    static func processObjectList() throws -> [AudioObjectID] {
        try AudioObjectID.systemObject.readArray(
            kAudioHardwarePropertyProcessObjectList,
            elementType: AudioObjectID.self,
            context: "processObjectList"
        )
    }

    static func defaultOutputDevice() throws -> AudioObjectID {
        try AudioObjectID.systemObject.read(
            kAudioHardwarePropertyDefaultOutputDevice,
            as: AudioObjectID.unknown,
            context: "defaultOutputDevice"
        )
    }

    static func defaultAlertDevice() throws -> AudioObjectID {
        try AudioObjectID.systemObject.read(
            kAudioHardwarePropertyDefaultSystemOutputDevice,
            as: AudioObjectID.unknown,
            context: "defaultAlertDevice"
        )
    }

    static func allDevices() throws -> [AudioObjectID] {
        try AudioObjectID.systemObject.readArray(
            kAudioHardwarePropertyDevices,
            elementType: AudioObjectID.self,
            context: "allDevices"
        )
    }

    /// Sets the system's default output device (both "media" and "system/alert
    /// sounds" defaults, matching what System Settings does when you pick a device).
    static func setDefaultOutputDevice(_ deviceID: AudioObjectID) throws {
        try AudioObjectID.systemObject.write(kAudioHardwarePropertyDefaultOutputDevice, value: deviceID, context: "setDefaultOutputDevice")
        try? AudioObjectID.systemObject.write(kAudioHardwarePropertyDefaultSystemOutputDevice, value: deviceID, context: "setDefaultSystemOutputDevice")
    }
}
