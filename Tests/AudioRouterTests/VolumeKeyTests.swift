import AppKit
import Combine
import XCTest

@MainActor
final class VolumeKeyTests: XCTestCase {
    @MainActor private final class FakeTap {
        let press: (VolumeKeyPress) -> Bool
        let disable: () -> Void
        init(_ press: @escaping (VolumeKeyPress) -> Bool, _ disable: @escaping () -> Void) { (self.press, self.disable) = (press, disable) }
    }

    private let scheduler = ManualScheduler()
    private let devices = FakeDeviceSource()
    private let accessibility = FakeAccessibility()
    private let defaults = MemoryDefaults()
    private var tapsMade = 0
    private weak var tap: FakeTap?
    private var shown: [String] = []
    private var audio: SystemAudioController!
    private var keys: VolumeKeyController!
    private var subscription: AnyCancellable?

    override func setUp() async throws {
        devices.list = [.speakers, .monitor]
        devices.defaultUID = "monitor"
        devices.volumes = ["speakers": 0.5]
        let store = AppPreferenceStore(defaults: defaults)
        store.saveSoftwareVolumes(["monitor": SoftwareVolume(volume: 0.5)])
        audio = SystemAudioController(source: devices, alert: FakeAlertVolume(), scheduler: scheduler, store: store)
        audio.start()
        scheduler.advance(by: 60) // It has stopped looking for late controls.
        makeKeys()
    }

    private func makeKeys() {
        keys = VolumeKeyController(systemAudio: audio, store: AppPreferenceStore(defaults: defaults), scheduler: scheduler, permission: accessibility) { [unowned self] in
            tapsMade += 1
            let new = FakeTap($0, $1)
            tap = new
            return new
        }
        keys.showFeedback = { [unowned self] in shown.append("\($0.uid) \($1) \($2)") }
        subscription = audio.$outputs.sink { [keys] in keys?.update($0) }
    }

    private func start() {
        accessibility.trusted = true
        keys.setEnabled(true)
    }

    /// Whether AudioRouter took it. What it does comes in the next turn.
    private func press(_ press: VolumeKeyPress) -> Bool? {
        let isTaken = tap?.press(press)
        scheduler.advance(by: 0)
        return isTaken
    }

    private var volume: SoftwareVolume? { audio.outputs.softwareVolumes["monitor"] }

    // MARK: Permission

    func testOffByDefaultAndTheSliderNeedsNoPermission() {
        audio.setVolume(0.3, for: .monitor)
        keys.refresh()
        scheduler.advance(by: 600)
        XCTAssertFalse(keys.isEnabled)
        XCTAssertEqual(volume?.volume, 0.3)
        XCTAssertEqual(tapsMade, 0)
        XCTAssertEqual(accessibility.checks, 0)
        XCTAssertEqual(accessibility.requests, 0)
    }

    func testTurningItOnAsksOnceAndStartsWhenGranted() {
        keys.setEnabled(true)
        XCTAssertTrue(keys.needsPermission)
        XCTAssertEqual(accessibility.requests, 1)
        XCTAssertEqual(tapsMade, 0)
        accessibility.trusted = true
        scheduler.advance(by: VolumeKeyController.permissionPollInterval)
        XCTAssertFalse(keys.needsPermission)
        XCTAssertNotNil(tap)
        XCTAssertEqual(scheduler.pendingCount, 0)
    }

    func testStopsLookingIfThePermissionIsNotGranted() {
        keys.setEnabled(true)
        scheduler.advance(by: 3600)
        XCTAssertLessThanOrEqual(accessibility.checks, VolumeKeyController.permissionPolls + 1)
        XCTAssertEqual(accessibility.requests, 1)
        XCTAssertEqual(scheduler.pendingCount, 0)
        accessibility.trusted = true
        keys.refresh() // The panel opens.
        XCTAssertNotNil(tap)
    }

    func testRememberedWithoutAskingAgain() {
        keys.setEnabled(true)
        makeKeys()
        XCTAssertTrue(keys.isEnabled)
        XCTAssertTrue(keys.needsPermission)
        XCTAssertEqual(accessibility.requests, 1)
    }

    func testRevokedPermissionOrTurningItOffReleasesTheKeys() {
        accessibility.trusted = true
        keys.setEnabled(true)
        XCTAssertNotNil(tap)
        accessibility.trusted = false
        keys.refresh()
        XCTAssertNil(tap)
        XCTAssertTrue(keys.needsPermission)
        accessibility.trusted = true
        keys.refresh()
        XCTAssertNotNil(tap)
        keys.setEnabled(false)
        XCTAssertNil(tap)
        XCTAssertFalse(keys.needsPermission)
    }

    func testTapThatMacOSKeepsDisablingDoesNotLoop() {
        accessibility.trusted = true
        keys.setEnabled(true)
        for _ in 0..<10 { tap?.disable() }
        XCTAssertEqual(tapsMade, 1)
        scheduler.advance(by: VolumeKeyController.restartDelay)
        XCTAssertEqual(tapsMade, 2)
        accessibility.trusted = false
        tap?.disable()
        scheduler.advance(by: 600)
        XCTAssertEqual(tapsMade, 2)
        XCTAssertNil(tap)
    }

    // MARK: Keys

    func testKeysAreOnlyTakenForADefaultOutputWithoutVolume() {
        accessibility.trusted = true
        keys.setEnabled(true)
        XCTAssertNotNil(tap)
        audio.setDefaultDevice(.speakers)
        XCTAssertNil(tap, "macOS handles these")
        audio.setDefaultDevice(.monitor)
        XCTAssertNotNil(tap)
        XCTAssertEqual(tapsMade, 2)
    }

    func testKeysChangeTheVolumeAndShowIt() {
        accessibility.trusted = true
        keys.setEnabled(true)
        XCTAssertEqual(press(.init(key: .up)), true)
        XCTAssertEqual(volume?.volume, 0.5625)
        XCTAssertEqual(press(.init(key: .up, isDown: false)), true, "both halves of the press")
        XCTAssertEqual(volume?.volume, 0.5625)
        XCTAssertEqual(press(.init(key: .down, isRepeat: true)), true)
        XCTAssertEqual(volume?.volume, 0.5)
        _ = press(.init(key: .down, isFine: true))
        XCTAssertEqual(volume?.volume, 0.484375)
        XCTAssertEqual(shown, ["monitor 0.5625 false", "monitor 0.5 false", "monitor 0.484375 false"])
        XCTAssertEqual(devices.volumes, ["speakers": 0.5])
        XCTAssertEqual(tapsMade, 1)
    }

    func testMuteKey() {
        accessibility.trusted = true
        keys.setEnabled(true)
        _ = press(.init(key: .mute))
        XCTAssertEqual(volume?.gain, 0)
        _ = press(.init(key: .mute, isRepeat: true))
        XCTAssertEqual(volume?.gain, 0, "holding it down doesn't flicker")
        _ = press(.init(key: .down))
        XCTAssertEqual(volume, SoftwareVolume(volume: 0.5, isMuted: true), "muted outputs keep their volume")
        _ = press(.init(key: .up))
        XCTAssertEqual(volume, SoftwareVolume(volume: 0.5625))
    }

    func testTheTapIsAnsweredBeforeAnythingChanges() {
        start()
        let before = audio.outputs
        for key: VolumeKeyPress.Key in [.up, .up, .mute, .up, .down] {
            XCTAssertEqual(tap?.press(.init(key: key)), true)
            XCTAssertEqual(tap?.press(.init(key: key, isDown: false)), true)
        }
        XCTAssertEqual(audio.outputs, before)
        XCTAssertTrue(shown.isEmpty)
        scheduler.advance(by: 0)
        XCTAssertEqual(shown, ["monitor 0.5625 false", "monitor 0.625 false", "monitor 0.625 true", "monitor 0.6875 false", "monitor 0.625 false"],
                       "all of them, in order")
    }

    /// macOS has to get this press, and the tap can't be released while it's being asked.
    func testKeyIsLeftToMacOSIfTheDeviceHasItsOwnVolumeByNow() {
        start()
        devices.volumes["monitor"] = 0.8
        XCTAssertEqual(tap?.press(.init(key: .up)), false)
        XCTAssertNotNil(tap)
        XCTAssertEqual(tap?.press(.init(key: .up, isDown: false)), false)
        scheduler.advance(by: 0)
        XCTAssertNil(tap)
        XCTAssertEqual(devices.volumes["monitor"], 0.8)
        XCTAssertTrue(shown.isEmpty)
    }

    func testKeyAlreadyTakenIsNotLostIfTheVolumeAppearsRightThen() {
        start()
        XCTAssertEqual(tap?.press(.init(key: .up)), true)
        devices.volumes["monitor"] = 0.5
        scheduler.advance(by: 0)
        XCTAssertEqual(devices.volumes["monitor"], 0.5625)
        XCTAssertNil(tap)
        XCTAssertEqual(shown, ["monitor 0.5625 false"])
    }

    func testReleaseOfAKeyThatMacOSGotIsAlsoForMacOS() {
        start()
        XCTAssertEqual(press(.init(key: .up, isDown: false)), false)
    }

    func testWithoutPermissionToCaptureAudioMacOSGetsTheKeys() {
        var asked = 0, canCapture = false
        keys.canChangeSound = { canCapture }
        keys.askToChangeSound = { asked += 1 }
        start()
        XCTAssertEqual(tap?.press(.init(key: .mute)), false)
        XCTAssertEqual(asked, 0, "not from the tap")
        XCTAssertEqual(press(.init(key: .mute, isDown: false)), false)
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(volume, SoftwareVolume(volume: 0.5))
        XCTAssertTrue(shown.isEmpty, "it would say that it's muted, and it isn't")
        canCapture = true
        XCTAssertEqual(press(.init(key: .mute)), true)
        XCTAssertEqual(volume?.gain, 0)
    }

    /// The tap asks for this type by number, and reads the key through AppKit.
    func testEventsSurviveTheTripThroughCoreGraphics() throws {
        let data = Int(NX_KEYTYPE_SOUND_DOWN) << 16 | Int(NX_KEYDOWN) << 8
        let sent = try XCTUnwrap(NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                                    windowNumber: 0, context: nil, subtype: 8, data1: data, data2: -1)?.cgEvent)
        XCTAssertEqual(sent.type.rawValue, VolumeKeyPress.systemDefined)
        let received = try XCTUnwrap(NSEvent(cgEvent: sent))
        XCTAssertEqual(VolumeKeyPress(subtype: received.subtype.rawValue, data: received.data1, modifiers: received.modifierFlags), .init(key: .down))
    }

    func testEventsAreRead() {
        func data(_ key: Int32, _ state: Int32, repeating: Bool = false) -> Int { Int(key) << 16 | Int(state) << 8 | (repeating ? 1 : 0) }
        func press(_ data: Int, _ modifiers: NSEvent.ModifierFlags = []) -> VolumeKeyPress? { VolumeKeyPress(subtype: 8, data: data, modifiers: modifiers) }
        XCTAssertEqual(press(data(NX_KEYTYPE_SOUND_UP, NX_KEYDOWN)), .init(key: .up))
        XCTAssertEqual(press(data(NX_KEYTYPE_SOUND_DOWN, NX_KEYDOWN, repeating: true)), .init(key: .down, isRepeat: true))
        XCTAssertEqual(press(data(NX_KEYTYPE_MUTE, NX_KEYUP)), .init(key: .mute, isDown: false))
        XCTAssertEqual(press(data(NX_KEYTYPE_SOUND_UP, NX_KEYDOWN), [.option, .shift]), .init(key: .up, isFine: true))
        XCTAssertNil(press(data(NX_KEYTYPE_SOUND_UP, NX_KEYDOWN), .option), "opens the Sound settings")
        XCTAssertNil(press(data(NX_KEYTYPE_PLAY, NX_KEYDOWN)))
        XCTAssertNil(VolumeKeyPress(subtype: 1, data: data(NX_KEYTYPE_SOUND_UP, NX_KEYDOWN), modifiers: []))
    }
}
