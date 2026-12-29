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

    func testFailedChangesBackOffAndExplicitSelectionCanRetry() {
        source.rejectDefault = true
        mic.lock(to: usb)
        scheduler.advance(by: 20)
        XCTAssertEqual(source.writes.count, 3)
        XCTAssertEqual(mic.current, builtIn)
        XCTAssertEqual(mic.lockState, .paused)
        XCTAssertEqual(scheduler.pendingCount, 1)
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
        mic.readInputs()
        XCTAssertEqual(mic.current, usb)
        XCTAssertEqual(source.writes.count, 3)
        scheduler.advance(by: 15)
        XCTAssertEqual(mic.current, builtIn)
        XCTAssertEqual(source.writes.count, 4)
        XCTAssertEqual(scheduler.pendingCount, 0)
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
        mic.setShortcut(.controlShiftCommandM)
        source.currentID = bluetooth.objectID
        launch()
        XCTAssertEqual(mic.current, usb)
        XCTAssertEqual(mic.preference.name, usb.name)
        XCTAssertEqual(mic.preference.shortcut, .controlShiftCommandM)
        XCTAssertEqual(shortcut.liveCount, 1)
        XCTAssertEqual(registered, [.controlShiftCommandM, .controlShiftCommandM])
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
        mic.setShortcut(.controlShiftCommandM)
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
        mic.setShortcut(.controlShiftCommandM)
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

    func testBackoffGrowsAndRecoversWithoutAnotherNotification() {
        source.rejectDefault = true
        mic.lock(to: usb)
        scheduler.advance(by: 3)
        XCTAssertEqual(source.writes.count, 3)
        for (index, delay) in [30.0, 60, 300].enumerated() {
            XCTAssertEqual(mic.lockState, .paused)
            scheduler.advance(by: delay - 1)
            mic.readInputs()
            mic.refresh()
            XCTAssertEqual(source.writes.count, 3 + index)
            if index == 2 { source.rejectDefault = false }
            scheduler.advance(by: 2)
            XCTAssertEqual(source.writes.count, 4 + index)
        }
        XCTAssertEqual(mic.lockState, .locked)
        XCTAssertEqual(mic.current, usb)
        XCTAssertEqual(scheduler.pendingCount, 0)
    }

    func testUnlockCancelsBackoff() {
        source.rejectDefault = true
        mic.lock(to: usb)
        scheduler.advance(by: 4)
        mic.lock(to: nil)
        scheduler.advance(by: 600)
        XCTAssertEqual(source.writes.count, 3)
        XCTAssertEqual(scheduler.pendingCount, 0)
    }

    func testBackoffStopsUntilConnectedInputsChange() {
        source.rejectDefault = true
        mic.lock(to: usb)
        scheduler.advance(by: 86_400)
        XCTAssertEqual(mic.lockState, .stopped)
        XCTAssertEqual(source.writes.count, 8)
        XCTAssertEqual(scheduler.pendingCount, 0)
        source.rejectDefault = false
        switchTo(bluetooth)
        XCTAssertEqual(source.writes.count, 8)
        source.list.removeAll { $0 == builtIn }
        source.changes.fire()
        scheduler.advance(by: 0.5)
        XCTAssertEqual(mic.lockState, .locked)
        XCTAssertEqual(source.writes.count, 9)
    }

    func testRepeatedSuccessfulOverridesAlsoStopUntilExplicitSelection() {
        mic.lock(to: builtIn)
        // Override every successful write before it can count as a stable lock.
        for _ in 0..<1200 {
            if source.currentID == builtIn.objectID { switchTo(usb) }
            scheduler.advance(by: 1)
        }
        XCTAssertEqual(mic.lockState, .stopped)
        XCTAssertEqual(source.writes.count, 8)
        mic.lock(to: builtIn)
        XCTAssertEqual(mic.lockState, .locked)
    }

    func testWakeRetriesImmediatelyDuringAndAfterBackoff() {
        for elapsed in [5.0, 86_400] {
            source.rejectDefault = true
            source.currentID = builtIn.objectID
            mic.lock(to: usb)
            scheduler.advance(by: elapsed)
            source.rejectDefault = false
            mic.systemDidWake()
            XCTAssertEqual(mic.lockState, .locked)
            XCTAssertEqual(mic.current, usb)
            scheduler.advance(by: 1)
            XCTAssertEqual(scheduler.pendingCount, 0)
        }
    }

    func testShortcutTargetsLockedMicBeforeNotificationAndDuringCooldown() {
        source.mutes[bluetooth.uid] = false
        mic.lock(to: builtIn)
        mic.setShortcut(.controlShiftCommandM)
        source.currentID = bluetooth.objectID
        source.changes.fire()
        shortcut.fire()
        XCTAssertEqual(source.mutes[bluetooth.uid], false)
        XCTAssertEqual(source.mutes[builtIn.uid], true)
        scheduler.advance(by: 0.4)
        shortcut.fire()
        switchTo(bluetooth)
        XCTAssertEqual(mic.lockState, .restoring)
        shortcut.fire()
        XCTAssertEqual(source.mutes[bluetooth.uid], false)
        XCTAssertEqual(mic.muted, false)
        scheduler.advance(by: 1)
        XCTAssertEqual(mic.current, builtIn)
        XCTAssertEqual(mic.muted, true)
        XCTAssertFalse(mic.muteFailed)
    }

    func testShortcutWarnsOnUnsupportedRejectedOrIgnoredMute() {
        var announcements: [String] = []
        mic.announceWarning = { announcements.append($0) }
        mic.setShortcut(.controlShiftCommandM)
        switchTo(bluetooth)
        shortcut.fire()
        XCTAssertTrue(mic.muteFailed)
        scheduler.advance(by: 5)
        XCTAssertFalse(mic.muteFailed)
        switchTo(builtIn)
        source.rejectMute = true
        shortcut.fire()
        XCTAssertTrue(mic.muteFailed)
        source.rejectMute = false
        source.deferMute = true
        shortcut.fire()
        XCTAssertFalse(mic.muteFailed)
        scheduler.advance(by: 0.4)
        XCTAssertTrue(mic.muteFailed)
        XCTAssertEqual(mic.muted, false)
        XCTAssertFalse(mic.hasMuteChanges)
        XCTAssertEqual(announcements.count, 3)
        XCTAssertEqual(announcements.last, mic.muteWarning)
    }

    func testFailedRestoreAnnouncesAndMutesTheLiveInputOnlyOnce() {
        mic.lock(to: builtIn)
        mic.setShortcut(.controlShiftCommandM)
        source.rejectDefault = true
        switchTo(usb)
        var announcements: [String] = []
        mic.announceWarning = { announcements.append($0) }
        shortcut.fire()
        XCTAssertEqual(source.mutes[builtIn.uid], true)
        XCTAssertEqual(source.mutes[usb.uid], false)
        scheduler.advance(by: 4)
        XCTAssertEqual(mic.lockState, .paused)
        XCTAssertEqual(mic.muted, true)
        XCTAssertEqual(source.mutes[usb.uid], true)
        XCTAssertEqual(announcements.count, 1)
        XCTAssertTrue(announcements.first?.contains(usb.name) == true)
        shortcut.fire()
        scheduler.advance(by: 600)
        XCTAssertEqual(source.mutes[usb.uid], false)
        XCTAssertEqual(announcements.count, 1)
    }

    func testFailedRestoreLeavesAnAlreadyMutedFallbackAlone() {
        source.mutes[usb.uid] = true
        mic.lock(to: builtIn)
        source.rejectDefault = true
        switchTo(usb)
        mic.toggleMute()
        scheduler.advance(by: 4)
        XCTAssertTrue(mic.muteFailed)
        XCTAssertEqual(source.muteWrites, 1)
        XCTAssertEqual(mic.mutedByAudioRouter(), [builtIn])
    }

    func testCancellingMuteDuringRestoreDoesNotMuteFallback() {
        mic.lock(to: builtIn)
        source.rejectDefault = true
        switchTo(usb)
        mic.toggleMute()
        mic.toggleMute()
        scheduler.advance(by: 4)
        XCTAssertFalse(mic.muteFailed)
        XCTAssertEqual(mic.muted, false)
        XCTAssertTrue(mic.mutedByAudioRouter().isEmpty)
    }

    func testImmediatelyAppliedMuteDoesNotWarnOnExternalChangeOrDisconnect() {
        mic.announceWarning = { _ in XCTFail("Already confirmed") }
        mic.toggleMute()
        source.mutes[builtIn.uid] = false
        source.muteChanges.fire()
        scheduler.advance(by: 0.4)
        XCTAssertFalse(mic.muteFailed)
        mic.toggleMute()
        source.list = [usb]
        switchTo(usb)
        scheduler.advance(by: 0.4)
        XCTAssertFalse(mic.muteFailed)
    }

    func testQuitWaitsForDelayedMuteAndChecksOriginalDevice() {
        source.deferMute = true
        mic.toggleMute()
        var settled = false
        mic.whenMuteSettles { settled = true }
        switchTo(usb)
        XCTAssertFalse(settled)
        source.mutes[builtIn.uid] = true
        scheduler.advance(by: 0.2)
        XCTAssertTrue(settled)
        XCTAssertFalse(mic.muteFailed)
        XCTAssertEqual(mic.mutedByAudioRouter(), [builtIn])
        var success: Bool?
        mic.unmuteForQuit([builtIn]) { success = $0 }
        scheduler.advance(by: 0.4)
        XCTAssertEqual(success, false)
        XCTAssertEqual(mic.mutedByAudioRouter(), [builtIn])
    }

    func testQuitOnlyUnmutesConfirmedInputsMutedByThisSession() {
        source.mutes[bluetooth.uid] = true
        mic.toggleMute()
        scheduler.advance(by: 0.4)
        switchTo(usb)
        mic.toggleMute()
        scheduler.advance(by: 0.4)
        XCTAssertEqual(mic.mutedByAudioRouter(), [builtIn, usb])
        source.mutes[builtIn.uid] = false
        source.muteChanges.fire()
        source.mutes[builtIn.uid] = true
        source.muteChanges.fire()
        XCTAssertEqual(mic.mutedByAudioRouter(), [usb])
        var success: Bool?
        mic.unmuteForQuit([usb]) { success = $0 }
        scheduler.advance(by: 0.4)
        XCTAssertEqual(success, true)
        XCTAssertEqual(source.mutes, [bluetooth.uid: true, builtIn.uid: true, usb.uid: false])
        XCTAssertFalse(mic.hasMuteChanges)
    }

    func testExternalRemuteDuringVerificationIsNotOursToUndo() {
        mic.toggleMute()
        source.mutes[builtIn.uid] = false
        source.muteChanges.fire()
        source.mutes[builtIn.uid] = true
        source.muteChanges.fire()
        scheduler.advance(by: 0.4)
        XCTAssertEqual(mic.muted, true)
        XCTAssertTrue(mic.mutedByAudioRouter().isEmpty)
    }

    func testRetiredShortcutDoesNotDiscardLockOrReserveNewKeys() {
        let data = Data(#"{"enabled":true,"uid":"usb","name":"USB","shortcut":"controlOptionM"}"#.utf8)
        defaults.set(data, forKey: AppPreferenceStore.microphoneKey)
        launch()
        XCTAssertEqual(mic.preference.shortcut, .off)
        XCTAssertTrue(registered.isEmpty)
        XCTAssertEqual(mic.current, usb)
    }
}
