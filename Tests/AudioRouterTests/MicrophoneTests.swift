import XCTest

@MainActor
final class MicrophoneTests: XCTestCase {
    private let scheduler = ManualScheduler()
    private let source = FakeInputSource()
    private let defaults = MemoryDefaults()
    private let builtIn = InputDevice(objectID: 10, uid: "mac", name: "MacBook Microphone")
    private let bluetooth = InputDevice(objectID: 20, uid: "bt", name: "AirPods")
    private let usb = InputDevice(objectID: 30, uid: "usb", name: "USB Microphone")
    private let shortcut = ObserverList()
    private var registered: [MicrophoneShortcut] = []
    private var mic: MicrophoneController!

    override func setUp() async throws {
        source.list = [builtIn, bluetooth, usb]
        source.currentID = builtIn.objectID
        source.mutes = [builtIn.uid: false, usb.uid: false]
        launch()
    }

    private func launch() {
        mic = MicrophoneController(source: source, scheduler: scheduler, store: AppPreferenceStore(defaults: defaults)) {
            [unowned self] choice, action in
            registered.append(choice)
            return shortcut.add(action)
        }
        mic.start()
    }

    private func switchTo(_ device: InputDevice?) {
        source.currentID = device?.objectID
        source.changes.fire()
        scheduler.advance(by: 0.2)
    }

    func testOffByDefaultAndOnlyOneListenerAfterRepeatedStart() {
        mic.start()
        XCTAssertEqual(source.changes.liveCount, 1)
        XCTAssertEqual(source.muteChanges.liveCount, 1)
        switchTo(bluetooth)
        XCTAssertEqual(mic.current, bluetooth)
        XCTAssertEqual(mic.lockState, .off)
        XCTAssertEqual(source.writes, [])
        XCTAssertTrue(registered.isEmpty)
    }

    func testRestoresAfterBluetoothAndOtherChangesWithoutChasingOwnNotifications() {
        mic.lock(to: builtIn)
        source.currentID = bluetooth.objectID
        for _ in 0..<20 { source.changes.fire() }
        scheduler.advance(by: 0.5)
        XCTAssertEqual(source.writes, [builtIn.objectID])
        XCTAssertEqual(mic.current, builtIn)
        XCTAssertEqual(mic.lockState, .locked)
        switchTo(usb)
        XCTAssertEqual(mic.lockState, .restoring)
        XCTAssertEqual(source.writes.count, 1)
        scheduler.advance(by: 2)
        XCTAssertEqual(source.writes, [builtIn.objectID, builtIn.objectID])
        XCTAssertEqual(mic.current, builtIn)
        XCTAssertEqual(scheduler.pendingCount, 0)
    }

    func testMissingInputLeavesFallbackAloneAndReturnsByUIDWithNewObjectID() {
        mic.lock(to: usb)
        source.list = [builtIn, bluetooth]
        switchTo(builtIn)
        XCTAssertEqual(mic.lockState, .disconnected)
        XCTAssertEqual(mic.current, builtIn)
        mic.toggleMute()
        XCTAssertEqual(source.mutes[builtIn.uid], true)
        XCTAssertEqual(source.mutes[usb.uid], false)
        switchTo(nil)
        scheduler.advance(by: 60)
        XCTAssertEqual(source.writes, [usb.objectID])
        XCTAssertNil(mic.current)
        XCTAssertNil(mic.muted)
        let replacement = InputDevice(objectID: 41, uid: usb.uid, name: "New name")
        source.list.append(replacement)
        switchTo(bluetooth)
        XCTAssertEqual(source.writes, [usb.objectID, replacement.objectID])
        XCTAssertEqual(mic.current, replacement)
        XCTAssertEqual(mic.lockState, .locked)
    }

    func testFailedChangesStopAndExplicitSelectionCanRetry() {
        source.rejectDefault = true
        mic.lock(to: usb)
        scheduler.advance(by: 60)
        XCTAssertEqual(source.writes.count, 3)
        XCTAssertEqual(mic.current, builtIn)
        XCTAssertEqual(mic.lockState, .paused)
        XCTAssertEqual(scheduler.pendingCount, 0)
        source.rejectDefault = false
        mic.lock(to: usb)
        XCTAssertEqual(mic.current, usb)
        XCTAssertEqual(mic.lockState, .locked)
    }

    func testSuccessfulButRepeatedlyOverriddenWritesAreAlsoLimited() {
        mic.lock(to: builtIn)
        for _ in 0..<30 { switchTo(bluetooth) }
        XCTAssertEqual(mic.lockState, .paused)
        XCTAssertEqual(source.writes.count, 3)
        scheduler.advance(by: 15)
        switchTo(usb)
        XCTAssertEqual(mic.current, builtIn)
        XCTAssertEqual(source.writes.count, 4)
    }

    func testAsyncWriteIsNotReportedAsLockedUntilConfirmed() {
        source.deferDefault = true
        mic.lock(to: usb)
        XCTAssertEqual(mic.current, builtIn)
        XCTAssertEqual(mic.lockState, .restoring)
        switchTo(usb)
        scheduler.advance(by: 5)
        XCTAssertEqual(mic.lockState, .locked)
        XCTAssertEqual(source.writes.count, 1)
    }

    func testDisconnectAndUnlockCancelPendingRetries() {
        source.deferDefault = true
        mic.lock(to: usb)
        source.list = [builtIn]
        switchTo(builtIn)
        scheduler.advance(by: 10)
        XCTAssertEqual(source.writes.count, 1)
        source.list.append(usb)
        switchTo(builtIn)
        mic.lock(to: nil)
        scheduler.advance(by: 10)
        XCTAssertEqual(mic.lockState, .off)
        XCTAssertEqual(source.writes.count, 2)
    }

    func testRelaunchRestoresLockAndShortcutAndRemembersUIDWhenDisabled() {
        mic.lock(to: usb)
        mic.setShortcut(.controlOptionM)
        source.currentID = bluetooth.objectID
        launch()
        XCTAssertEqual(mic.current, usb)
        XCTAssertEqual(mic.preference.name, usb.name)
        XCTAssertEqual(mic.preference.shortcut, .controlOptionM)
        XCTAssertEqual(shortcut.liveCount, 1)
        XCTAssertEqual(registered, [.controlOptionM, .controlOptionM])
        mic.lock(to: nil)
        mic.setShortcut(.off)
        source.currentID = builtIn.objectID
        launch()
        XCTAssertEqual(mic.current, builtIn)
        XCTAssertEqual(mic.preference.uid, usb.uid)
        XCTAssertEqual(mic.lockState, .off)
        XCTAssertEqual(shortcut.liveCount, 0)
        XCTAssertEqual(source.changes.liveCount, 1)
    }

    func testCorruptPreferencesAreInert() {
        defaults.set(Data("broken".utf8), forKey: AppPreferenceStore.microphoneKey)
        launch()
        XCTAssertEqual(mic.preference, .init())
        XCTAssertTrue(source.writes.isEmpty)
        XCTAssertTrue(registered.isEmpty)
    }

    func testPanelAndShortcutReadLiveDefaultAndMuteState() {
        mic.toggleMute()
        XCTAssertEqual(mic.muted, true)
        mic.setShortcut(.controlOptionM)
        shortcut.fire()
        XCTAssertEqual(mic.muted, false)
        mic.setShortcut(.optionShiftCommandM)
        source.currentID = usb.objectID
        source.changes.fire()
        shortcut.fire()
        XCTAssertEqual(source.mutes[builtIn.uid], false)
        XCTAssertEqual(source.mutes[usb.uid], true)
        XCTAssertEqual(source.muteChanges.liveCount, 1)
        source.mutes[usb.uid] = false
        source.muteChanges.fire()
        XCTAssertEqual(mic.muted, false)
        mic.setShortcut(.off)
        shortcut.fire()
        XCTAssertEqual(source.muteWrites, 3)
    }

    func testUnavailableShortcutDoesNotDisablePanel() {
        mic = MicrophoneController(source: source, scheduler: scheduler, store: AppPreferenceStore(defaults: defaults),
                                   register: { _, _ in nil })
        mic.start()
        mic.setShortcut(.controlOptionM)
        XCTAssertTrue(mic.shortcutUnavailable)
        mic.toggleMute()
        XCTAssertEqual(mic.muted, true)
        mic.setShortcut(.off)
        XCTAssertFalse(mic.shortcutUnavailable)
    }

    func testUnsupportedMissingOrFailedMuteDoesNotClaimSuccess() {
        switchTo(bluetooth)
        mic.toggleMute()
        XCTAssertNil(mic.muted)
        switchTo(nil)
        mic.toggleMute()
        XCTAssertEqual(source.muteWrites, 0)
        switchTo(builtIn)
        source.rejectMute = true
        mic.toggleMute()
        XCTAssertFalse(try XCTUnwrap(mic.muted))
        XCTAssertTrue(mic.muteFailed)
        source.rejectMute = false
        mic.toggleMute()
        XCTAssertTrue(try XCTUnwrap(mic.muted))
        XCTAssertFalse(mic.muteFailed)
    }
}
