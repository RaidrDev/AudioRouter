import CoreAudio
import XCTest

/// Outputs without a volume of their own, whose volume is applied to every app that plays on them.
/// The monitor here has none, and the speakers and headphones do.
@MainActor
final class SoftwareVolumeTests: XCTestCase {
    private let scheduler = ManualScheduler()
    private let processes = FakeProcessSource()
    private let devices = FakeDeviceSource()
    private let permission = FakePermission(.authorized)
    private let defaults = MemoryDefaults()
    private var routes: [FakeRoute] = []
    private var brokenDevices: Set<String> = []
    private var services: AppServices!

    private var store: AppPreferenceStore { AppPreferenceStore(defaults: defaults) }
    private var audio: SystemAudioController { services.systemAudio }
    private var routing: RoutingManager { services.routing }
    private var live: [FakeRoute] { routes.filter { !$0.isStopped } }
    private func route(_ app: String) -> FakeRoute? { live.first { $0.process.id == app } }

    override func setUp() async throws {
        devices.list = [.speakers, .headphones, .monitor]
        devices.defaultUID = "monitor"
        devices.volumes = ["speakers": 0.5, "headphones": 0.5]
        devices.mutes = ["speakers": false, "headphones": false]
    }

    private func launch() {
        routes = []
        services = AppServices(
            processStore: AudioProcessStore(source: processes, scheduler: scheduler),
            systemAudio: SystemAudioController(source: devices, alert: FakeAlertVolume(), scheduler: scheduler, store: store),
            microphone: MicrophoneController(source: FakeInputSource(), scheduler: scheduler, store: store),
            routing: RoutingManager(store: store, permission: permission, scheduler: scheduler, repairsTaps: true) { [unowned self] process, device, source, gain, _ in
                if let device, brokenDevices.contains(device.uid) { throw CoreAudioError.noResponse }
                let route = FakeRoute(process: process, device: device, source: source, gain: gain)
                routes.append(route)
                return route
            },
            profileStore: store,
            scheduler: scheduler)
        services.start()
    }

    private func play(_ app: String, _ objectID: AudioObjectID, on output: OutputDevice = .monitor) {
        processes.add(objectID, pid: pid_t(objectID), app: app, playing: true)
        processes.entries[objectID]?.outputs = [output.objectID]
    }

    private func move(_ objectID: AudioObjectID, to output: OutputDevice) {
        processes.entries[objectID]?.outputs = [output.objectID]
        processes.activity.fire()
        scheduler.advance(by: 0.05)
    }

    private func changeDevices(_ list: [OutputDevice], defaultUID: String?) {
        devices.list = list
        devices.defaultUID = defaultUID
        devices.deviceChanges.fire()
        scheduler.advance(by: 0.11)
    }

    // MARK: The volume itself

    func testGainFollowsTheEarAndIsExactAtTheEnds() {
        XCTAssertEqual(SoftwareVolume(volume: 0).gain, 0)
        XCTAssertEqual(SoftwareVolume(volume: 0.5).gain, 0.25)
        XCTAssertEqual(SoftwareVolume(volume: 1).gain, 1)
        XCTAssertEqual(SoftwareVolume(volume: 0.5, isMuted: true).gain, 0)
        XCTAssertEqual(SoftwareVolume(volume: 7).volume, 1)
        XCTAssertEqual(SoftwareVolume(volume: .nan).volume, 1)
    }

    func testKeysMoveInStepsLikeMacOS() {
        XCTAssertEqual(SoftwareVolume.stepped(0.5, up: true), 0.5625)
        XCTAssertEqual(SoftwareVolume.stepped(0.5, up: false), 0.4375)
        XCTAssertEqual(SoftwareVolume.stepped(0.52, up: true), 0.5625, "to the next step, not past it")
        XCTAssertEqual(SoftwareVolume.stepped(0.52, up: false), 0.5)
        XCTAssertEqual(SoftwareVolume.stepped(0.5, up: true, fine: true), 0.515625)
        XCTAssertEqual(SoftwareVolume.stepped(1, up: true), 1)
        XCTAssertEqual(SoftwareVolume.stepped(0, up: false), 0)
        var volume: Float = 0
        for _ in 0..<16 { volume = SoftwareVolume.stepped(volume, up: true) }
        XCTAssertEqual(volume, 1, "exactly, or it would never be let go")
    }

    // MARK: Which devices

    func testOnlyDevicesWithoutVolumeGetOne() {
        let combined = OutputDevice(objectID: 50, uid: "combined", name: "Combined", transportType: kAudioDeviceTransportTypeAggregate)
        devices.list.append(combined)
        launch()
        XCTAssertEqual(audio.outputs.softwareVolumes, ["monitor": SoftwareVolume()])
        services.panelVisibilityChanged(true)
        XCTAssertEqual(audio.deviceVolumes, ["speakers": 0.5, "headphones": 0.5, "monitor": 1])
        XCTAssertEqual(audio.deviceMutes["monitor"], false)

        audio.setVolume(0.2, for: .speakers)
        XCTAssertEqual(devices.volumes["speakers"], 0.2)
        XCTAssertTrue(audio.outputs.gains.isEmpty)
    }

    func testDeviceThatTurnsOutToHaveVolumeIsLeftAlone() {
        play("music", 100)
        launch()
        audio.setVolume(0.5, for: .monitor)
        XCTAssertEqual(live.count, 1)
        devices.volumes["monitor"] = 0.8
        services.panelVisibilityChanged(true)
        scheduler.advance(by: 2)
        XCTAssertEqual(audio.deviceVolumes["monitor"], 0.8)
        XCTAssertTrue(live.isEmpty)
    }

    func testVolumeThatAppearsLateIsUsedRightAway() {
        play("music", 100)
        launch()
        audio.setVolume(0.5, for: .monitor)
        devices.volumes["monitor"] = 0.8
        audio.adjustDefaultVolume(steps: -1)
        XCTAssertEqual(devices.volumes["monitor"] ?? 0, 0.75, accuracy: 0.0001)
        XCTAssertTrue(audio.outputs.gains.isEmpty, "turned down once, not twice")
        scheduler.advance(by: 2)
        XCTAssertTrue(live.isEmpty)
    }

    /// With the panel closed and nobody touching anything.
    func testVolumeThatAppearsLateReplacesTheSavedOneByItself() {
        for driverSaysSo in [true, false] {
            store.saveSoftwareVolumes(["monitor": SoftwareVolume(volume: 0.5)])
            devices.volumes["monitor"] = nil
            play("music", 100)
            launch()
            XCTAssertEqual(live.map(\.gain), [0.25])
            devices.volumes["monitor"] = 0.8
            if driverSaysSo { devices.formatChanges.fire() }
            scheduler.advance(by: driverSaysSo ? 0.2 : 1)
            XCTAssertTrue(audio.outputs.softwareVolumes.isEmpty)
            scheduler.advance(by: RoutingManager.dragPause)
            XCTAssertTrue(live.isEmpty, "turned down once, not twice")
            XCTAssertEqual(store.loadSoftwareVolumes(), [:], "it must not come back some day")
            XCTAssertEqual(devices.volumes["monitor"], 0.8)
        }
    }

    func testItStopsLookingForControlsSoon() {
        launch()
        let enumerations = devices.enumerations
        scheduler.advance(by: 3600)
        XCTAssertEqual(devices.enumerations, enumerations, "looking doesn't list every device again")
        devices.volumes["monitor"] = 0.8 // Too late for the timers. Only macOS can say so.
        scheduler.advance(by: 3600)
        XCTAssertNotNil(audio.outputs.softwareVolumes["monitor"])
        devices.formatChanges.fire()
        scheduler.advance(by: 0.2)
        XCTAssertNil(audio.outputs.softwareVolumes["monitor"])
    }

    func testMutedDeviceStaysMutedWhenItsOwnControlsAppear() {
        launch()
        audio.toggleMute(for: .monitor)
        devices.volumes["monitor"] = 0.8
        devices.mutes["monitor"] = false
        devices.formatChanges.fire()
        scheduler.advance(by: 0.2)
        XCTAssertEqual(devices.mutes["monitor"], true)
        XCTAssertTrue(audio.isMuted(.monitor))
        XCTAssertTrue(audio.outputs.gains.isEmpty)
    }

    func testMuteOfTheDeviceThatAppearsLateAndAudioRoutersAreOne() {
        launch()
        services.panelVisibilityChanged(true)
        audio.setVolume(0.5, for: .monitor)
        audio.toggleMute(for: .monitor)
        devices.mutes["monitor"] = false
        services.panelVisibilityChanged(false)
        services.panelVisibilityChanged(true)
        XCTAssertEqual(audio.deviceMutes["monitor"], true, "it's silent, whoever did it")
        audio.toggleMute(for: .monitor)
        XCTAssertEqual(audio.deviceMutes["monitor"], false)
        XCTAssertEqual(audio.outputs.gains, ["monitor": 0.25], "it sounds again")
        XCTAssertEqual(devices.mutes["monitor"], false)
        audio.toggleMute(for: .monitor)
        XCTAssertEqual(audio.deviceMutes["monitor"], true)
        XCTAssertEqual(devices.mutes["monitor"], true)
        audio.toggleMute(for: .monitor)
        XCTAssertEqual(audio.outputs.gains, ["monitor": 0.25])
        XCTAssertEqual(devices.mutes["monitor"], false)
    }

    func testSliderFollowsTheVolumeThatAppearedLate() {
        devices.list = [.monitor] // Hearing about another one would refresh this one too.
        launch()
        services.panelVisibilityChanged(true)
        devices.volumes["monitor"] = 0.8
        devices.formatChanges.fire()
        scheduler.advance(by: 0.2)
        XCTAssertEqual(audio.deviceVolumes["monitor"], 0.8)
        devices.volumes["monitor"] = 0.3 // From the monitor's own buttons.
        devices.volumeChanges.fire()
        scheduler.advance(by: 0.06)
        XCTAssertEqual(audio.deviceVolumes["monitor"], 0.3)
        XCTAssertEqual(devices.volumeChanges.liveCount, 1)
    }

    func testMuteOfTheDeviceItselfIsUsedIfItHasOne() {
        devices.mutes["monitor"] = false
        launch()
        services.panelVisibilityChanged(true)
        audio.toggleMute(for: .monitor)
        XCTAssertEqual(devices.mutes["monitor"], true)
        XCTAssertEqual(audio.deviceMutes["monitor"], true)
        XCTAssertTrue(audio.outputs.gains.isEmpty)
        audio.setVolume(0.5, for: .monitor)
        XCTAssertEqual(audio.deviceMutes["monitor"], true)
        audio.stepVolume(of: .monitor, up: true, fine: false)
        XCTAssertEqual(devices.mutes["monitor"], false)
    }

    func testMutedOutputRejectsVolumeChangesLikeTheOthers() {
        launch()
        services.panelVisibilityChanged(true)
        audio.setVolume(0.5, for: .monitor)
        audio.toggleMute(for: .monitor)
        audio.setVolume(0.9, for: .monitor)
        audio.adjustDefaultVolume(steps: 2)
        XCTAssertEqual(audio.outputs.softwareVolumes["monitor"], SoftwareVolume(volume: 0.5, isMuted: true))
        XCTAssertEqual(audio.deviceVolumes["monitor"], 0.5)
        XCTAssertEqual(audio.deviceMutes["monitor"], true)
        audio.toggleMute(for: .monitor)
        XCTAssertEqual(audio.outputs.softwareVolumes["monitor"], SoftwareVolume(volume: 0.5))
    }

    func testTypedPercentageReachesTheSound() throws {
        play("music", 100)
        launch()
        services.panelVisibilityChanged(true)
        let shown = try XCTUnwrap(audio.deviceVolumes["monitor"])
        let typed = try XCTUnwrap(VolumeEdit(original: shown).result("30%", current: shown, maximum: 100))
        audio.setVolume(typed, for: .monitor)
        XCTAssertEqual(audio.deviceVolumes["monitor"], 0.3)
        XCTAssertEqual(live[0].gain, 0.09, accuracy: 0.0001)
        audio.setVolume(try XCTUnwrap(VolumePercent.parse("100", maximum: 100)), for: .monitor)
        scheduler.advance(by: 2)
        XCTAssertTrue(live.isEmpty)
    }

    func testScrollingOverTheIconWorksWithThePanelClosedAndGetsBackToExactlyFullVolume() {
        play("music", 100)
        launch()
        for _ in 0..<20 { audio.adjustDefaultVolume(steps: -1) }
        XCTAssertEqual(live.map(\.gain), [0])
        for _ in 0..<20 { audio.adjustDefaultVolume(steps: 1) }
        XCTAssertTrue(audio.outputs.gains.isEmpty)
        scheduler.advance(by: 2)
        XCTAssertTrue(live.isEmpty)
    }

    // MARK: Bypass

    func testNothingIsTappedAtFullVolume() {
        permission.status = .notDetermined
        play("music", 100)
        launch()
        scheduler.advance(by: 60)
        XCTAssertTrue(routes.isEmpty)
        XCTAssertEqual(permission.requests, 0)
    }

    func testDraggingToFullVolumeKeepsTheRouteAndThenLetsGo() {
        play("music", 100)
        launch()
        for volume: Float in [0.9, 0.5, 0.95, 1, 0.98, 1] {
            audio.setVolume(volume, for: .monitor)
            scheduler.advance(by: 0.1)
        }
        XCTAssertEqual(routes.count, 1, "changing the volume doesn't rebuild the route")
        XCTAssertEqual(live.map(\.gain), [1])
        scheduler.advance(by: RoutingManager.dragPause)
        XCTAssertTrue(live.isEmpty, "even though it's still playing")
    }

    // MARK: Together with each app's volume

    func testTurnsDownEveryAppOnTheDeviceAndNoOther() {
        store.save(["chat": AppPreference(volume: 0.5), "game": AppPreference(volume: 1.5), "video": AppPreference(deviceUID: "headphones", volume: 0.5)])
        for (index, app) in ["music", "chat", "game", "video"].enumerated() { play(app, AudioObjectID(100 + index)) }
        launch()
        audio.setVolume(0.5, for: .monitor)
        XCTAssertEqual(route("music")?.gain, 0.25)
        XCTAssertEqual(route("chat")?.gain, 0.125)
        XCTAssertEqual(route("game")?.gain, 0.375)
        XCTAssertEqual(route("video")?.gain, 0.5)
        XCTAssertEqual(route("video")?.device, .headphones)
        XCTAssertNil(routing.preferences["music"], "it isn't a choice about the app")
        XCTAssertNil(routing.states["music"])
        XCTAssertTrue(live.allSatisfy(\.isRunning))
    }

    func testAppSentToTheDeviceIsTurnedDownWhileItIsNotTheDefault() {
        devices.defaultUID = "speakers"
        store.save(["music": AppPreference(deviceUID: "monitor", volume: 0.5)])
        play("music", 100, on: .speakers)
        play("chat", 101, on: .speakers)
        launch()
        audio.setVolume(0.5, for: .monitor)
        XCTAssertEqual(route("music")?.gain, 0.125)
        XCTAssertNil(route("chat"))
    }

    func testMutingTheDeviceSilencesEverythingOnIt() {
        store.save(["game": AppPreference(volume: 1.5)])
        play("music", 100)
        play("game", 101)
        launch()
        audio.setVolume(0.5, for: .monitor)
        audio.toggleMute(for: .monitor)
        XCTAssertEqual(live.map(\.gain), [0, 0])
        XCTAssertEqual(routing.preference(for: "game").volume, 1.5)
        XCTAssertFalse(routing.preference(for: "game").isMuted)
        audio.toggleMute(for: .monitor)
        XCTAssertEqual(route("music")?.gain, 0.25)
        XCTAssertEqual(route("game")?.gain, 0.375)
        XCTAssertEqual(routes.count, 2, "muting doesn't rebuild anything")
    }

    func testAppThatPickedTheDeviceItselfStaysThere() {
        devices.defaultUID = "speakers"
        play("music", 100, on: .monitor)
        launch()
        audio.setVolume(0.5, for: .monitor)
        XCTAssertEqual(live.map(\.device), [.monitor])
        devices.defaultUID = "monitor"
        changeDevices(devices.list, defaultUID: "monitor")
        play("chat", 101, on: .speakers)
        processes.list.fire()
        scheduler.advance(by: 1)
        XCTAssertNil(route("chat"), "it plays on the speakers, whatever the default is")
        XCTAssertNotNil(route("music"))
    }

    func testChangingTheVolumeOfAnAppThatPickedItsDeviceDoesNotMoveIt() {
        devices.defaultUID = "speakers"
        play("music", 100, on: .headphones)
        launch()
        routing.setVolume(0.5, for: "music")
        XCTAssertEqual(live.map(\.device), [.headphones])
        routing.setVolume(1, for: "music")
        XCTAssertEqual(live.map(\.gain), [1], "until the drag ends")
        routing.setVolume(0.8, for: "music")
        XCTAssertEqual(routes.map(\.device), [.headphones])
        // It goes to the default one by itself, and follows it from then on.
        move(100, to: .speakers)
        XCTAssertEqual(live.map(\.device), [.speakers])
        audio.setDefaultDevice(.headphones)
        XCTAssertEqual(live.map(\.device), [.headphones])
        move(100, to: .headphones)
        scheduler.advance(by: 5)
        XCTAssertEqual(routes.count, 3)
        XCTAssertEqual(live.map(\.gain), [0.8])
    }

    // MARK: Apps that aren't playing

    func testQuietAppsAreReadyOneByOneWithoutStartingTheDevice() {
        for index in 0..<4 { processes.add(AudioObjectID(100 + index), pid: pid_t(1 + index), app: "app\(index)", playing: false) }
        processes.entries[200] = .init(pid: 200, identity: ProcessIdentity(key: "pid:200", name: "daemon", bundleURL: nil, kind: .system), playing: false)
        play("music", 100 + 10)
        launch()
        audio.setVolume(0.5, for: .monitor)
        XCTAssertTrue(route("music")?.isRunning == true)
        XCTAssertEqual(live.count, 2, "the one that plays, and the first of the others")
        scheduler.advance(by: 0.5)
        XCTAssertEqual(live.count, 5)
        XCTAssertNil(route("pid:200"))
        XCTAssertEqual(live.filter(\.isRunning).map(\.process.id), ["music"])

        processes.entries[200]?.playing = true
        processes.activity.fire()
        scheduler.advance(by: 0.1)
        XCTAssertEqual(route("pid:200")?.gain, 0.25, "until it makes a sound")

        audio.setVolume(1, for: .monitor)
        scheduler.advance(by: 2)
        XCTAssertTrue(live.isEmpty)
    }

    private func addAlertService() {
        processes.entries[200] = .init(pid: 200, identity: ProcessIdentity(key: "pid:200", name: "systemsoundserverd", bundleURL: nil, kind: .system, playsAlerts: true), playing: false)
    }

    func testAlertsAreReadyBeforeTheySound() {
        addAlertService()
        launch()
        XCTAssertTrue(routes.isEmpty)
        audio.toggleMute(for: .monitor)
        XCTAssertEqual(route("pid:200")?.gain, 0)
        XCTAssertEqual(route("pid:200")?.isRunning, false)
        processes.entries[200]?.playing = true
        processes.entries[200]?.outputs = [OutputDevice.monitor.objectID]
        processes.activity.fire()
        scheduler.advance(by: 0.1)
        XCTAssertEqual(routes.count, 1)
        XCTAssertEqual(live.map(\.isRunning), [true])
        audio.toggleMute(for: .monitor)
        scheduler.advance(by: 2)
        XCTAssertTrue(live.isEmpty)
    }

    func testAlertsOnAnotherDeviceAreLeftThere() {
        addAlertService()
        devices.separateAlertUID = "speakers"
        launch()
        audio.setVolume(0.5, for: .monitor)
        scheduler.advance(by: 1)
        XCTAssertTrue(live.isEmpty)

        devices.defaultUID = "speakers"
        devices.separateAlertUID = "monitor"
        changeDevices(devices.list, defaultUID: "speakers")
        XCTAssertEqual(live.map(\.device), [.monitor])
        XCTAssertEqual(live.map(\.gain), [0.25])
    }

    func testAlertServiceIsRecognized() {
        XCTAssertTrue(CoreAudioProcessSource.isAlertService("systemsoundserverd"))
        XCTAssertTrue(CoreAudioProcessSource.isAlertService("com.apple.audio.SystemSoundServer-OSX"))
        XCTAssertFalse(CoreAudioProcessSource.isAlertService("com.apple.mediaremoted"))
        XCTAssertFalse(CoreAudioProcessSource.isAlertService(nil))
    }

    func testQuietAppThatCannotBeTappedDoesNotKeepTheOthersWaiting() {
        brokenDevices = ["monitor"]
        for index in 0..<4 { processes.add(AudioObjectID(100 + index), pid: pid_t(1 + index), app: "app\(index)", playing: false) }
        launch()
        audio.setVolume(0.5, for: .monitor)
        scheduler.advance(by: 0.5)
        XCTAssertEqual(live.map(\.device), [nil, nil, nil, nil])
    }

    // MARK: Remembering

    func testVolumeAndMuteAreRememberedForEachDevice() {
        let dac = OutputDevice(objectID: 60, uid: "dac", name: "DAC", transportType: kAudioDeviceTransportTypeUSB)
        devices.list.append(dac)
        play("music", 100)
        launch()
        audio.setVolume(0.5, for: .monitor)
        audio.setVolume(0.3, for: dac)
        audio.toggleMute(for: dac)
        routing.shutDown()

        launch()
        XCTAssertEqual(audio.outputs.softwareVolumes, ["monitor": SoftwareVolume(volume: 0.5), "dac": SoftwareVolume(volume: 0.3, isMuted: true)])
        XCTAssertEqual(live.map(\.gain), [0.25], "without opening the panel")
        audio.setVolume(1, for: .monitor)
        XCTAssertEqual(store.loadSoftwareVolumes(), ["dac": SoftwareVolume(volume: 0.3, isMuted: true)])
    }

    func testVolumesSavedWithFewerFieldsOrDamagedAreHandled() {
        defaults.set(Data(#"{"monitor":{"volume":0.5},"dac":{"isMuted":true},"old":{"volume":9}}"#.utf8), forKey: AppPreferenceStore.softwareVolumesKey)
        XCTAssertEqual(store.loadSoftwareVolumes(), [
            "monitor": SoftwareVolume(volume: 0.5), "dac": SoftwareVolume(isMuted: true), "old": SoftwareVolume(),
        ])
        defaults.set(Data("nonsense".utf8), forKey: AppPreferenceStore.softwareVolumesKey)
        XCTAssertEqual(store.loadSoftwareVolumes(), [:])
    }

    // MARK: Changing outputs

    func testLeavingTheDeviceHoldsTheAppUntilItGetsToTheNewOne() {
        play("music", 100)
        launch()
        audio.setVolume(0.2, for: .monitor)
        audio.setDefaultDevice(.speakers)
        XCTAssertEqual(live.map(\.device), [.monitor], "let go now, it would be heard at full volume")
        move(100, to: .speakers)
        XCTAssertTrue(live.isEmpty)
        scheduler.advance(by: 5)
        XCTAssertEqual(routes.count, 1)
    }

    func testAppThatDoesNotFollowTheDefaultStaysTurnedDown() {
        play("music", 100)
        launch()
        audio.setVolume(0.5, for: .monitor)
        audio.setDefaultDevice(.speakers)
        scheduler.advance(by: 5)
        XCTAssertEqual(live.map(\.device), [.monitor])
        XCTAssertEqual(live.map(\.gain), [0.25])
        XCTAssertEqual(routes.count, 1)
    }

    func testChoosingATurnedDownDeviceNeverPlaysAtFullVolume() {
        store.saveSoftwareVolumes(["monitor": SoftwareVolume(volume: 0.5)])
        devices.defaultUID = "speakers"
        play("music", 100, on: .speakers)
        launch()
        XCTAssertTrue(live.isEmpty)
        var gainsBefore: [Float] = []
        devices.onSetDefault = { [unowned self] in gainsBefore = live.map(\.gain) }
        audio.setDefaultDevice(.monitor)
        XCTAssertEqual(gainsBefore, [0.25], "its route was there before macOS moved the app")
        move(100, to: .monitor)
        scheduler.advance(by: 5)
        XCTAssertEqual(routes.count, 1)
        XCTAssertEqual(live.map(\.device), [.monitor])
    }

    func testFailingToChooseADeviceUndoesIt() {
        store.saveSoftwareVolumes(["monitor": SoftwareVolume(volume: 0.5)])
        devices.defaultUID = "speakers"
        devices.rejectDefault = true
        play("music", 100, on: .speakers)
        launch()
        audio.setDefaultDevice(.monitor)
        XCTAssertEqual(audio.defaultDeviceUID, "speakers")
        scheduler.advance(by: 2)
        XCTAssertTrue(live.isEmpty)
    }

    func testUnpluggingLeavesNothingBehindAndPluggingBackRestoresTheVolume() {
        play("music", 100)
        processes.add(101, pid: 9, app: "paused", playing: false)
        launch()
        audio.setVolume(0.5, for: .monitor)
        scheduler.advance(by: 0.2)
        XCTAssertEqual(live.count, 2)

        changeDevices([.speakers, .headphones], defaultUID: nil) // macOS hasn't chosen another one yet.
        changeDevices([.speakers, .headphones], defaultUID: "speakers")
        move(100, to: .speakers)
        scheduler.advance(by: 1)
        XCTAssertTrue(live.isEmpty)
        XCTAssertTrue(audio.outputs.softwareVolumes.isEmpty)

        changeDevices([.speakers, .headphones, .monitor], defaultUID: "monitor")
        move(100, to: .monitor)
        scheduler.advance(by: 1)
        XCTAssertEqual(route("music")?.gain, 0.25)
        XCTAssertEqual(live.count, 2)
    }

    /// Even if macOS never says where the app went.
    func testUnpluggingDoesNotWaitForever() {
        play("music", 100)
        launch()
        audio.setVolume(0.5, for: .monitor)
        changeDevices([.speakers, .headphones], defaultUID: "speakers")
        scheduler.advance(by: RoutingManager.handoverTime)
        XCTAssertTrue(live.isEmpty)
    }

    func testWakingRebuildsTheRoutes() {
        play("music", 100)
        launch()
        audio.setVolume(0.5, for: .monitor)
        services.willSleep()
        XCTAssertFalse(live[0].isRunning)
        services.didWake()
        XCTAssertEqual(routes.count, 2)
        XCTAssertEqual(live.map(\.gain), [0.25])
    }

    func testQuittingReleasesEveryApp() {
        play("music", 100)
        launch()
        audio.setVolume(0.5, for: .monitor)
        routing.shutDown()
        XCTAssertTrue(live.isEmpty)
    }

    // MARK: When something fails

    func testBrokenDeviceSilencesInsteadOfPlayingAtFullVolume() {
        brokenDevices = ["monitor"]
        play("music", 100)
        launch()
        audio.setVolume(0.2, for: .monitor)
        XCTAssertEqual(live.map(\.device), [nil])
        guard case .failed = routing.states["music"] else { return XCTFail("\(routing.states)") }
        brokenDevices = []
        scheduler.advance(by: 1.1)
        XCTAssertEqual(live.map(\.device), [.monitor])
        scheduler.advance(by: 5)
        XCTAssertNil(routing.states["music"])
    }

    func testAppWhoseOwnDeviceFailsIsTurnedDownOnTheDefault() {
        store.save(["music": AppPreference(deviceUID: "headphones")])
        store.saveSoftwareVolumes(["monitor": SoftwareVolume(volume: 0.5)])
        brokenDevices = ["headphones"]
        play("music", 100)
        launch()
        XCTAssertEqual(live.map(\.device), [.monitor])
        XCTAssertEqual(live.map(\.gain), [0.25])
    }

    /// It picked the monitor itself, and the speakers could be at any volume.
    func testAppOnATurnedDownDeviceThatFailsIsNotMovedToTheDefault() {
        devices.defaultUID = "speakers"
        brokenDevices = ["monitor"]
        play("music", 100, on: .monitor)
        launch()
        audio.setVolume(0.2, for: .monitor)
        XCTAssertEqual(live.map(\.device), [nil])
        scheduler.advance(by: 600)
        XCTAssertEqual(live.map(\.device), [nil])
        XCTAssertTrue(routes.allSatisfy { $0.device != .speakers })
    }

    /// Without the headphones it would be back on the monitor, that it picked itself.
    func testAppWhoseChosenDeviceFailsGoesWhereItWouldBeWithoutIt() {
        devices.defaultUID = "speakers"
        store.save(["music": AppPreference(deviceUID: "headphones")])
        store.saveSoftwareVolumes(["monitor": SoftwareVolume(volume: 0.5)])
        brokenDevices = ["headphones"]
        play("music", 100, on: .monitor)
        launch()
        XCTAssertEqual(live.map(\.device), [.monitor])
        XCTAssertEqual(live.map(\.gain), [0.25])
    }

    func testAppWhoseOwnDeviceIsMissingIsTurnedDownOnTheDefault() {
        store.save(["music": AppPreference(deviceUID: "gone", volume: 1.5)])
        store.saveSoftwareVolumes(["monitor": SoftwareVolume(volume: 0.5)])
        play("music", 100)
        launch()
        XCTAssertEqual(live.map(\.gain), [0.25], "without the boost, that was for the other device")
        XCTAssertEqual(routing.states["music"], .deviceMissing(name: nil, substitute: .systemDefault))
    }

    // MARK: Permission

    func testPermissionIsRequestedWhenTurningTheDeviceDown() {
        permission.status = .notDetermined
        play("music", 100)
        launch()
        XCTAssertEqual(permission.requests, 0)
        audio.setVolume(0.5, for: .monitor)
        XCTAssertEqual(permission.requests, 1)
        XCTAssertEqual(live.map(\.gain), [0.25])
    }

    func testWithoutPermissionItWaitsForIt() {
        permission.status = .denied
        play("music", 100)
        launch()
        audio.setVolume(0.5, for: .monitor)
        XCTAssertTrue(routes.isEmpty)
        permission.status = .authorized
        scheduler.advance(by: RoutingManager.permissionPollInterval + 0.1)
        XCTAssertEqual(live.map(\.gain), [0.25])
    }

    func testVolumeKeysAreLeftToMacOSWithoutIt() {
        permission.status = .notDetermined
        permission.answer = .denied
        play("music", 100)
        launch()
        let keys = services.volumeKeys
        XCTAssertFalse(keys.canChangeSound())
        keys.askToChangeSound()
        XCTAssertEqual(permission.requests, 1)
        XCTAssertFalse(keys.canChangeSound())
        keys.askToChangeSound()
        XCTAssertEqual(permission.requests, 1, "macOS only asks once")
        permission.status = .authorized
        keys.askToChangeSound()
        XCTAssertTrue(keys.canChangeSound())
    }

    // MARK: Profiles

    /// Written by the version right before this one. Nothing about it may need converting.
    func testProfilesSavedBeforeOpenWithoutErrors() throws {
        let saved = Data(#"{"lastAppliedID":"6F1C2B7E-0000-4000-8000-000000000001","profiles":[{"apps":{"music":{"appName":"Music","deviceName":"Monitor","deviceUID":"monitor","isMuted":false,"isPinned":false,"volume":0.5}},"id":"6F1C2B7E-0000-4000-8000-000000000001","microphone":{"locked":{"_0":{"name":"USB Mic","uid":"mic"}}},"name":"Desk","trigger":{"name":"Monitor","uid":"monitor"}}],"version":1}"#.utf8)
        defaults.set(saved, forKey: AppPreferenceStore.profilesKey)
        XCTAssertTrue(ProfileLibrary.isFullyReadable(saved))
        play("music", 100)
        launch()
        let profile = try XCTUnwrap(services.profiles.profiles.first)
        XCTAssertEqual(profile, AudioProfile(
            id: try XCTUnwrap(UUID(uuidString: "6F1C2B7E-0000-4000-8000-000000000001")), name: "Desk",
            apps: ["music": AppPreference(deviceUID: "monitor", deviceName: "Monitor", appName: "Music", volume: 0.5)],
            microphone: .locked(.init(uid: "mic", name: "USB Mic")), trigger: .init(uid: "monitor", name: "Monitor")))
        XCTAssertTrue(audio.outputs.gains.isEmpty, "devices start at 100%, as they were")

        services.profiles.apply(profile.id)
        XCTAssertEqual(route("music")?.gain, 0.5)
        XCTAssertEqual(services.profiles.active?.id, profile.id)
        services.profiles.rename(profile.id, to: "Office")
        XCTAssertNil(defaults.data(forKey: AppPreferenceStore.unreadableProfilesKey))
        // An older version can still read what this one saves.
        let header = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(defaults.data(forKey: AppPreferenceStore.profilesKey))) as? [String: Any])
        XCTAssertEqual(header["version"] as? Int, 1)
        XCTAssertEqual(Set(header.keys), ["version", "profiles", "lastAppliedID"])
    }

    func testProfileLinkedToTheDeviceAppliesOnTopOfItsVolume() {
        let profile = AudioProfile(name: "Desk", apps: ["music": AppPreference(volume: 0.5)], trigger: .init(uid: "monitor", name: "Monitor"))
        store.saveProfiles(ProfileLibrary(profiles: [profile]))
        store.saveSoftwareVolumes(["monitor": SoftwareVolume(volume: 0.5)])
        devices.list = [.speakers]
        devices.defaultUID = "speakers"
        play("music", 100, on: .speakers)
        play("chat", 101, on: .speakers)
        launch()
        changeDevices([.speakers, .monitor], defaultUID: "monitor")
        move(100, to: .monitor)
        move(101, to: .monitor)
        scheduler.advance(by: ProfileController.settleTime)
        XCTAssertEqual(services.profiles.active?.id, profile.id)
        XCTAssertEqual(route("music")?.gain, 0.125)
        XCTAssertEqual(route("chat")?.gain, 0.25)
        audio.setVolume(0.2, for: .monitor)
        XCTAssertEqual(services.profiles.active?.id, profile.id, "the device's volume isn't part of it")
    }
}
