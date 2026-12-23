import CoreAudio
import XCTest

/// Everything the app does with routes, wired as in production except for Core Audio itself.
@MainActor
final class RoutingTests: XCTestCase {
    private let scheduler = ManualScheduler()
    private let processes = FakeProcessSource()
    private let devices = FakeDeviceSource()
    private let alert = FakeAlertVolume()
    private let permission = FakePermission(.authorized)
    private let defaults = UserDefaults.temporary()
    private var routes: [FakeRoute] = []
    private var configureRoute: (FakeRoute) -> Void = { _ in }
    private var creationError: (any Error)?
    private var services: AppServices!

    private var routing: RoutingManager { services.routing }
    private var live: [FakeRoute] { routes.filter { !$0.isStopped } }

    override func setUp() async throws {
        devices.list = [.speakers, .headphones]
        devices.defaultUID = "speakers"
        devices.volumes = ["speakers": 0.5]
        devices.mutes = ["speakers": false]
    }

    private func launch() {
        services = AppServices(
            processStore: AudioProcessStore(source: processes, scheduler: scheduler),
            systemAudio: SystemAudioController(source: devices, alert: alert, scheduler: scheduler),
            routing: RoutingManager(store: AppPreferenceStore(defaults: defaults), permission: permission, scheduler: scheduler) { [unowned self] process, device, gain in
                if let creationError { throw creationError }
                let route = FakeRoute(process: process, device: device, gain: gain)
                configureRoute(route)
                routes.append(route)
                return route
            }
        )
        services.start()
    }

    private func save(_ preference: AppPreference, for app: String = "music") {
        AppPreferenceStore(defaults: defaults).save([app: preference])
    }

    private func setPlaying(_ playing: Bool, _ objectID: AudioObjectID = 100) {
        processes.entries[objectID]?.playing = playing
        processes.activity.fire()
        scheduler.advance(by: 0.1)
    }

    private func changeDevices(_ list: [OutputDevice], defaultUID: String = "speakers") {
        devices.list = list
        devices.defaultUID = defaultUID
        devices.deviceChanges.fire()
        scheduler.advance(by: 0.2)
    }

    // MARK: Launch

    func testSavedRouteAndVolumeAreRestoredWithoutOpeningThePanel() {
        save(AppPreference(deviceUID: "headphones", deviceName: "Headphones", volume: 0.3))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        XCTAssertEqual(live.count, 1)
        XCTAssertEqual(live[0].device.uid, "headphones")
        XCTAssertEqual(live[0].gain, 0.3)
        XCTAssertTrue(live[0].isRunning)
        XCTAssertEqual(alert.reads, 0, "nothing runs AppleScript until the panel opens")
    }

    func testRoutesFromVersion021AreKept() {
        defaults.set(["music": "headphones"], forKey: AppPreferenceStore.legacyKey)
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        XCTAssertEqual(live.map(\.device.uid), ["headphones"])
        XCTAssertEqual(live[0].gain, 1)

        routing.setDevice(.speakers, for: "music")
        XCTAssertEqual(defaults.dictionary(forKey: AppPreferenceStore.legacyKey) as? [String: String], ["music": "speakers"])
    }

    func testStartingAndOpeningThePanelRepeatedlyAddsNothing() {
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        services.panelVisibilityChanged(true)
        services.panelVisibilityChanged(false)
        func resources() -> [Int] {
            [scheduler.pendingCount, processes.list.liveCount, processes.activity.liveCount, processes.applications.liveCount,
             devices.deviceChanges.liveCount, devices.formatChanges.liveCount, devices.volumeChanges.liveCount]
        }
        let afterOne = resources()
        for _ in 0..<19 {
            services.start()
            services.processStore.start()
            services.systemAudio.start()
            services.panelVisibilityChanged(true)
            services.panelVisibilityChanged(false)
        }
        XCTAssertEqual(resources(), afterOne)
        XCTAssertEqual(devices.volumeChanges.liveCount, 0, "volumes are only followed while the panel is open")
    }

    func testIdleAppDoesNotEnumerateDevicesOrRunScripts() {
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        let before = (devices.enumerations, alert.reads, processes.identityLookups)
        scheduler.advance(by: 600)
        XCTAssertEqual(devices.enumerations, before.0)
        XCTAssertEqual(alert.reads, before.1)
        XCTAssertEqual(processes.identityLookups, before.2)
    }

    // MARK: Apps coming and going

    func testRelaunchedAppGoesBackToItsDeviceInUnderTwoSeconds() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()

        processes.entries[100] = nil
        processes.list.fire()
        scheduler.advance(by: 0.5)
        XCTAssertTrue(live.isEmpty)

        processes.add(200, pid: 2, app: "music", playing: true)
        processes.list.fire()
        scheduler.advance(by: 2)
        XCTAssertEqual(live.map(\.process.objectIDs), [[200]])
        XCTAssertTrue(live[0].isRunning)
    }

    func testNewHelperProcessJoinsTheRoute() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        processes.add(101, pid: 2, app: "music", playing: true)
        processes.list.fire()
        scheduler.advance(by: 0.5)
        XCTAssertEqual(live.map(\.process.objectIDs), [[100, 101]])
    }

    func testMissedNotificationIsCaughtByTheSafetyRefresh() {
        save(AppPreference(deviceUID: "headphones"))
        launch()
        processes.add(100, pid: 1, app: "music", playing: true)
        scheduler.advance(by: AudioProcessStore.safetyInterval + 0.1)
        XCTAssertEqual(live.count, 1)
    }

    // MARK: Volume

    func testVolumeAndMuteSurviveARestart() {
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        routing.setDevice(.headphones, for: "music")
        routing.setVolume(0.2, for: "music")
        routing.toggleMute(for: "music")
        XCTAssertEqual(live[0].gain, 0)
        XCTAssertEqual(routes.count, 1, "changing the volume doesn't rebuild the route")

        services.routing.shutDown()
        routes = []
        launch()
        XCTAssertEqual(live[0].gain, 0)
        routing.toggleMute(for: "music")
        XCTAssertEqual(live[0].gain, 0.2)
    }

    // MARK: Devices

    func testUnpluggingTheDeviceKeepsTheVolumeOnTheDefaultOutput() {
        save(AppPreference(deviceUID: "headphones", deviceName: "Headphones", volume: 0.2))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        changeDevices([.speakers])
        XCTAssertEqual(live.map(\.device.uid), ["speakers"])
        XCTAssertEqual(live[0].gain, 0.2)
        XCTAssertEqual(routing.states["music"], .deviceMissing(name: "Headphones"))
        XCTAssertEqual(routing.preference(for: "music").deviceUID, "headphones", "the choice is remembered")
    }

    func testUnpluggingTheDeviceAtFullVolumeReleasesTheApp() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        changeDevices([.speakers])
        XCTAssertTrue(live.isEmpty)
    }

    func testFormatChangeRebuildsTheRoute() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        // A Bluetooth headset switching to call mode.
        var mono = OutputDevice.headphones
        mono.format = OutputFormat(streamChannelCounts: [1], sampleRate: 16_000)
        devices.list = [.speakers, mono]
        devices.formatChanges.fire()
        scheduler.advance(by: 0.2)
        XCTAssertEqual(live.map(\.device), [mono])
        XCTAssertEqual(routes.count, 2)
    }

    func testRepeatedDeviceNotificationsWithoutChangesDoNotTouchTheRoute() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        // Creating a route adds a private device, which makes Core Audio send this.
        for _ in 0..<10 { changeDevices(devices.list) }
        XCTAssertEqual(routes.count, 1)
    }

    func testOutputsWithoutVolumeAreNotShownAsFullVolume() {
        launch()
        services.panelVisibilityChanged(true)
        XCTAssertEqual(services.systemAudio.deviceVolumes, ["speakers": 0.5])
        XCTAssertNil(services.systemAudio.deviceMutes["headphones"])
        devices.volumes["speakers"] = 0.7
        devices.volumeChanges.fire()
        scheduler.advance(by: 0.1)
        XCTAssertEqual(services.systemAudio.deviceVolumes["speakers"], 0.7)
    }

    // MARK: Permission

    func testWithoutPermissionTheAppIsLeftAlone() {
        permission.status = .denied
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        XCTAssertTrue(routes.isEmpty, "a tap without permission would only silence the app")
        XCTAssertEqual(routing.states["music"], .needsPermission)
        XCTAssertEqual(permission.requests, 0)

        permission.status = .authorized
        scheduler.advance(by: RoutingManager.permissionPollInterval + 0.1)
        XCTAssertEqual(live.count, 1)
    }

    func testPermissionIsRequestedWhenRoutingTheFirstApp() {
        permission.status = .notDetermined
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        XCTAssertEqual(permission.requests, 0)
        routing.setDevice(.headphones, for: "music")
        XCTAssertEqual(permission.requests, 1)
        XCTAssertEqual(live.count, 1)
    }

    func testRevokedPermissionReleasesTheApp() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        permission.status = .denied
        services.panelVisibilityChanged(true)
        XCTAssertTrue(live.isEmpty)
    }

    // MARK: Sleep

    func testQuietAppReleasesTheDeviceSoTheMacCanSleep() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        setPlaying(false)
        scheduler.advance(by: RoutingManager.idleGrace - 5)
        XCTAssertTrue(live[0].isRunning, "a short pause doesn't stop the device")
        scheduler.advance(by: 10)
        XCTAssertFalse(live[0].isRunning)
        XCTAssertFalse(live[0].isStopped, "the app stays silenced on the default output")
        XCTAssertEqual(scheduler.pendingCount, 1, "only the safety refresh keeps running")

        setPlaying(true)
        XCTAssertTrue(live[0].isRunning)
        XCTAssertEqual(routes.count, 1)
    }

    func testShortPausesDoNotAddUp() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        for _ in 0..<5 {
            setPlaying(false)
            scheduler.advance(by: 20)
            setPlaying(true)
            scheduler.advance(by: 5)
        }
        XCTAssertEqual(live[0].starts, 1)
    }

    func testIdleAppIsPreparedButItsDeviceIsNotStarted() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: false)
        launch()
        XCTAssertEqual(live.count, 1)
        XCTAssertFalse(live[0].isRunning)
    }

    func testSleepStopsDevicesAndWakeRebuildsRoutes() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        routing.systemWillSleep()
        XCTAssertFalse(live[0].isRunning)
        setPlaying(true)
        XCTAssertFalse(live[0].isRunning, "nothing restarts on the way to sleep")
        routing.systemDidWake()
        XCTAssertEqual(routes.count, 2)
        XCTAssertEqual(live.count, 1)
        XCTAssertTrue(live[0].isRunning)
    }

    func testLostWakeNotificationDoesNotLeaveTheAppSilent() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        routing.systemWillSleep()
        scheduler.advance(by: RoutingManager.missedWakeTimeout + 0.1)
        XCTAssertTrue(live[0].isRunning)
    }

    // MARK: Failures

    func testFailedRouteIsRetriedAndThenGivesTheAppBack() {
        creationError = CoreAudioError.osStatus("test", -50)
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        guard case .failed = routing.states["music"] else { return XCTFail("\(routing.states)") }

        creationError = nil
        scheduler.advance(by: 1.1)
        XCTAssertEqual(live.count, 1)
        scheduler.advance(by: 5)
        XCTAssertEqual(routing.states["music"], .active(deviceUID: "headphones"))
    }

    func testDeviceThatNeverRespondsDoesNotKeepTheAppSilent() {
        configureRoute = { $0.responds = false }
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        scheduler.advance(by: 600)
        XCTAssertTrue(live.isEmpty)
        XCTAssertEqual(routes.count, RoutingManager.retryDelays.count + 1, "it gives up after a few attempts")
        guard case .failed = routing.states["music"] else { return XCTFail("\(routing.states)") }

        configureRoute = { _ in }
        routing.setDevice(.headphones, for: "music")
        scheduler.advance(by: 5)
        XCTAssertEqual(live.count, 1)
        XCTAssertEqual(routing.states["music"], .active(deviceUID: "headphones"))
    }

    func testQuittingReleasesEveryApp() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        routing.shutDown()
        XCTAssertTrue(live.isEmpty)
    }
}
