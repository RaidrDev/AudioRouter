import CoreAudio
import XCTest

/// The one place where fakes would prove nothing: whether Core Audio really stops calling.
/// Uses an empty private device that only this process can see. No sound goes through it.
@MainActor
final class PropertyListenerTests: XCTestCase {
    func testReleasedListenerIsNeverCalledAgain() throws {
        var device = AudioObjectID.unknown
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: OutputDevice.aggregatePrefix + "test",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
        ]
        guard AudioHardwareCreateAggregateDevice(description as CFDictionary, &device) == noErr else {
            throw XCTSkip("no Core Audio here")
        }
        defer { AudioHardwareDestroyAggregateDevice(device) }

        func rename(to name: String) throws {
            var composition = description
            composition[kAudioAggregateDeviceNameKey] = OutputDevice.aggregatePrefix + name
            let value = Unmanaged.passRetained(composition as CFDictionary)
            defer { value.release() }
            try device.write(kAudioAggregateDevicePropertyComposition, value: value, context: "rename")
            RunLoop.main.run(until: Date() + 0.3)
        }

        var kept = 0, released = 0
        let listener = PropertyListener(device, kAudioObjectPropertyName) { kept += 1 }
        var other = PropertyListener(device, kAudioObjectPropertyName) { released += 1 }
        XCTAssertNotNil(other)
        try rename(to: "one")
        XCTAssertGreaterThan(kept, 0)
        XCTAssertGreaterThan(released, 0)

        other = nil
        kept = 0
        released = 0
        try rename(to: "two")
        XCTAssertGreaterThan(kept, 0, "removing one listener doesn't remove the others")
        XCTAssertEqual(released, 0)
        withExtendedLifetime(listener) {}
    }
}
