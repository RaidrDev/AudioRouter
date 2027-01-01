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
    private let defaults = MemoryDefaults()
    private var routes: [FakeRoute] = []
    private var configureRoute: (FakeRoute) -> Void = { _ in }
    private var creationError: (any Error)?
    private var onRouteStopped: () -> Void = {}
    private var brokenDevices: Set<String> = []
    /// How many of the next routes that only silence the app can't be created.
    private var silenceFailures = 0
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
            systemAudio: SystemAudioController(source: devices, alert: alert, scheduler: scheduler, store: AppPreferenceStore(defaults: defaults)),
            microphone: MicrophoneController(source: FakeInputSource(), scheduler: scheduler, store: AppPreferenceStore(defaults: defaults)),
            routing: RoutingManager(store: AppPreferenceStore(defaults: defaults), permission: permission, scheduler: scheduler, repairsTaps: true) { [unowned self] process, device, source, gain, _ in
                if let creationError { throw creationError }
                if let device, brokenDevices.contains(device.uid) { throw CoreAudioError.unsupportedFormat("test") }
                if device == nil, silenceFailures > 0 {
                    silenceFailures -= 1
                    throw CoreAudioError.osStatus("silence", -50)
                }
                let route = FakeRoute(process: process, device: device, source: source, gain: gain)
                configureRoute(route)
                route.onStop = { [unowned self] in onRouteStopped() }
                routes.append(route)
                return route
            },
            profileStore: AppPreferenceStore(defaults: defaults),
            scheduler: scheduler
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
        XCTAssertEqual(live[0].device?.uid, "headphones")
        XCTAssertEqual(live[0].gain, 0.3)
        XCTAssertTrue(live[0].isRunning)
        XCTAssertEqual(alert.reads, 0, "nothing runs AppleScript until the panel opens")
    }

    func testRoutesFromVersion021AreKept() {
        defaults.set(["music": "headphones"], forKey: AppPreferenceStore.legacyKey)
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        XCTAssertEqual(live.map(\.device?.uid), ["headphones"])
        XCTAssertEqual(live[0].gain, 1)

        routing.setDevice(.speakers, for: "music")
        XCTAssertEqual(defaults.dictionary(forKey: AppPreferenceStore.legacyKey) as? [String: String], ["music": "speakers"])
    }

    func testRoutesChangedWithAnOlderVersionAreRespected() {
        processes.add(100, pid: 1, app: "music", playing: true)
        let store = AppPreferenceStore(defaults: defaults)
        store.save(["music": AppPreference(deviceUID: "headphones", volume: 0.3), "chat": AppPreference(deviceUID: "headphones")])
        // 0.2.1 only knows about this key.
        defaults.set(["music": "speakers", "game": "headphones"], forKey: AppPreferenceStore.legacyKey)
        XCTAssertEqual(store.load(), [
            "music": AppPreference(deviceUID: "speakers", volume: 0.3), "game": AppPreference(deviceUID: "headphones"),
        ])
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

    func testItsOwnAudioProcessIsNeverObserved() {
        processes.add(100, pid: getpid(), app: "audiorouter", playing: true)
        launch()
        scheduler.advance(by: 60)
        XCTAssertEqual(processes.activity.liveCount, 0)
        XCTAssertEqual(processes.identityLookups, 0)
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

    func testUnmutingAfterDraggingToZeroGoesBackToTheVolumeBeforeTheDrag() {
        save(AppPreference(deviceUID: "headphones", volume: 0.15))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        for volume in [0.1, 0.05, 0.01, 0] as [Float] {
            scheduler.advance(by: 0.05)
            routing.setVolume(volume, for: "music")
        }
        XCTAssertEqual(live[0].gain, 0)
        routing.toggleMute(for: "music")
        XCTAssertEqual(live[0].gain, 0.15)
    }

    // MARK: Devices

    func testUnpluggingTheDeviceKeepsTheVolumeOnTheDefaultOutput() {
        save(AppPreference(deviceUID: "headphones", deviceName: "Headphones", volume: 0.2))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        changeDevices([.speakers])
        scheduler.advance(by: RoutingManager.reconnectGrace)
        XCTAssertEqual(live.map(\.device?.uid), ["speakers"])
        XCTAssertEqual(live[0].gain, 0.2)
        XCTAssertEqual(routing.states["music"], .deviceMissing(name: "Headphones", substitute: .systemDefault))
        XCTAssertEqual(routing.preference(for: "music").deviceUID, "headphones", "the choice is remembered")
    }

    func testUnpluggingTheDeviceAtFullVolumeReleasesTheApp() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        changeDevices([.speakers])
        scheduler.advance(by: RoutingManager.reconnectGrace)
        XCTAssertTrue(live.isEmpty)
    }

    /// Every moment at which the app could be heard outside a route, however short.
    private func assertNeverReleased(_ line: UInt = #line, during changes: () -> Void) {
        var gaps = 0
        onRouteStopped = { [unowned self] in if live.isEmpty { gaps += 1 } }
        changes()
        onRouteStopped = {}
        XCTAssertEqual(gaps, 0, "the app was let go for a moment", line: line)
    }

    func testShortDropoutIsSilentAndGoesBackOnItsOwn() {
        save(AppPreference(deviceUID: "headphones", deviceName: "Headphones", volume: 0.2))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        assertNeverReleased {
            changeDevices([.speakers])
            XCTAssertEqual(live.count, 1)
            XCTAssertNil(live[0].device, "silenced, not on the speakers")
            XCTAssertEqual(routing.states["music"], .reconnecting(name: "Headphones"))
            changeDevices([.speakers, .headphones])
        }
        XCTAssertEqual(live.map(\.device), [.headphones], "back without waiting")
        XCTAssertTrue(live[0].isRunning)
        XCTAssertFalse(routes.contains { $0.device == .speakers })
    }

    func testDeviceThatComesBackLaterIsUsedOnceItIsStable() {
        save(AppPreference(deviceUID: "headphones", volume: 0.2))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        changeDevices([.speakers])
        scheduler.advance(by: 60)
        assertNeverReleased {
            // A bad cable: comes and goes before settling.
            for _ in 0..<5 {
                changeDevices([.speakers, .headphones])
                scheduler.advance(by: 0.3)
                changeDevices([.speakers])
                scheduler.advance(by: 0.3)
            }
            XCTAssertEqual(live.map(\.device), [.speakers])
            XCTAssertEqual(routes.count, 3, "headphones, silence and speakers: nothing for the flapping")
            changeDevices([.speakers, .headphones])
            scheduler.advance(by: RoutingManager.settleTime)
        }
        XCTAssertEqual(live.map(\.device), [.headphones])
        XCTAssertEqual(live[0].gain, 0.2)
        XCTAssertEqual(routing.states["music"], .active(deviceUID: "headphones"))
    }

    func testChoosingADeviceThatJustCameBackDoesNotWait() {
        processes.add(100, pid: 1, app: "music", playing: true)
        devices.list = [.speakers]
        launch()
        changeDevices([.speakers, .headphones])
        routing.setDevice(.headphones, for: "music")
        XCTAssertEqual(live.map(\.device), [.headphones])
    }

    func testBoostIsNotCarriedToTheFallback() {
        save(AppPreference(deviceUID: "headphones", volume: 1.5))
        routing(fallback: .device(uid: "monitor", name: "Monitor"))
        processes.add(100, pid: 1, app: "music", playing: true)
        devices.list = [.speakers, .monitor]
        launch()
        XCTAssertEqual(live.map(\.device), [.monitor])
        XCTAssertEqual(live[0].gain, 1)
        XCTAssertEqual(routing.preference(for: "music").volume, 1.5)
    }

    /// Off the speakers' route, on the way back at the boost, and never at both or in between.
    func testReconnectingRestoresABoost() {
        save(AppPreference(deviceUID: "headphones", deviceName: "Headphones", volume: 1.5))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        XCTAssertEqual(live[0].gain, 1.5)
        changeDevices([.speakers])
        XCTAssertEqual(live.map(\.device), [nil], "two seconds of silence first")
        scheduler.advance(by: RoutingManager.reconnectGrace)
        XCTAssertTrue(live.isEmpty, "then macOS plays it on the default output, at 100%")
        XCTAssertEqual(routing.states["music"], .deviceMissing(name: "Headphones", substitute: .systemDefault))
        XCTAssertFalse(routes.contains { $0.device == .speakers && $0.gain > 1 })

        changeDevices([.speakers, .headphones])
        scheduler.advance(by: RoutingManager.settleTime)
        XCTAssertEqual(live.map(\.device), [.headphones])
        XCTAssertEqual(live[0].gain, 1.5)
        XCTAssertTrue(live[0].isRunning)
        XCTAssertEqual(routing.states["music"], .active(deviceUID: "headphones"))
    }

    func testReconnectingABoostedAppAfterSilenceNeverReachesTheSpeakers() {
        routing(fallback: .silence)
        save(AppPreference(deviceUID: "headphones", deviceName: "Headphones", volume: 1.5))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        assertNeverReleased {
            changeDevices([.speakers])
            scheduler.advance(by: 600)
            XCTAssertEqual(live.map(\.device), [nil])
            XCTAssertEqual(routing.states["music"], .deviceMissing(name: "Headphones", substitute: .silence))
            changeDevices([.speakers, .headphones])
            scheduler.advance(by: RoutingManager.settleTime)
        }
        XCTAssertEqual(live.map(\.device), [.headphones])
        XCTAssertEqual(live[0].gain, 1.5)
        XCTAssertTrue(live[0].isRunning)
        XCTAssertFalse(routes.contains { $0.device == .speakers })
    }

    func testMutedAppStaysMutedOnTheFallback() {
        save(AppPreference(deviceUID: "headphones", volume: 1.5, isMuted: true))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        assertNeverReleased {
            changeDevices([.speakers])
            scheduler.advance(by: RoutingManager.reconnectGrace)
        }
        XCTAssertEqual(live.map(\.gain), [0])
    }

    private func routing(fallback: FallbackOutput) {
        AppPreferenceStore(defaults: defaults).saveFallback(fallback)
    }

    func testFallbackDevice() {
        routing(fallback: .device(uid: "monitor", name: "Monitor"))
        save(AppPreference(deviceUID: "headphones", deviceName: "Headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        devices.list = [.speakers, .headphones, .monitor]
        launch()
        changeDevices([.speakers, .monitor])
        scheduler.advance(by: RoutingManager.reconnectGrace)
        XCTAssertEqual(live.map(\.device), [.monitor])
        XCTAssertEqual(routing.states["music"], .deviceMissing(name: "Headphones", substitute: .device(name: "Monitor")))

        changeDevices([.speakers])
        XCTAssertTrue(live.isEmpty, "without the fallback either, macOS plays it")
        XCTAssertEqual(routing.states["music"], .deviceMissing(name: "Headphones", substitute: .systemDefault))
    }

    func testSilentFallbackNeverReachesTheSpeakers() {
        save(AppPreference(deviceUID: "headphones", deviceName: "Headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        routing.setFallback(.silence)
        assertNeverReleased {
            changeDevices([.speakers])
            scheduler.advance(by: 600)
            XCTAssertEqual(live.count, 1)
            XCTAssertNil(live[0].device)
            XCTAssertFalse(live[0].isRunning, "no device is kept awake to play silence")
            XCTAssertEqual(routing.states["music"], .deviceMissing(name: "Headphones", substitute: .silence))
        }
        services.routing.shutDown()
        routes = []
        launch()
        XCTAssertEqual(routing.fallback, .silence, "remembered")
        XCTAssertEqual(live.map(\.device), [nil], "also when the device is missing from the start")
        routing.setFallback(.systemDefault)
        XCTAssertTrue(live.isEmpty)
    }

    // MARK: Following the default output

    func testVolumeWithoutADeviceFollowsTheDefaultOutput() {
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        routing.setVolume(0.4, for: "music")
        XCTAssertEqual(live.map(\.device), [.speakers])
        XCTAssertEqual(live[0].gain, 0.4)
        assertNeverReleased { changeDevices([.speakers, .headphones], defaultUID: "headphones") }
        XCTAssertEqual(live.map(\.device), [.headphones])
        XCTAssertEqual(live[0].gain, 0.4)
        XCTAssertNil(routing.preference(for: "music").deviceUID)

        services.routing.shutDown()
        routes = []
        launch()
        XCTAssertEqual(live.map(\.gain), [0.4], "remembered")
    }

    func testUnpluggingTheDefaultOutputNeverPlaysAtFullVolume() {
        save(AppPreference(volume: 0.2))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        changeDevices([.speakers, .headphones], defaultUID: "headphones")
        assertNeverReleased {
            changeDevices([.speakers], defaultUID: "headphones") // macOS hasn't chosen another one yet.
            XCTAssertEqual(live.map(\.device), [nil])
            changeDevices([.speakers], defaultUID: "speakers")
        }
        XCTAssertEqual(live.map(\.device), [.speakers])
        XCTAssertEqual(live[0].gain, 0.2)
    }

    func testMeterUsesOnlyExistingRoutesIncludingOneKeptAtUnity() {
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        services.panelVisibilityChanged(true)
        XCTAssertNil(routing.meterSample(for: "music"))
        XCTAssertTrue(routes.isEmpty)
        routing.setVolume(0.5, for: "music")
        live[0].level = 0.025
        routing.setVolume(1, for: "music")
        XCTAssertEqual(routing.meterSample(for: "music")?.peak, 0.025)
        setPlaying(false)
        XCTAssertNil(routing.meterSample(for: "music"))
    }

    func testDraggingPastFullVolumeDoesNotDropTheRoute() {
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        assertNeverReleased {
            for volume: Float in [0.9, 1, 1.1, 1, 0.8, 1] { routing.setVolume(volume, for: "music") }
        }
        XCTAssertEqual(routes.count, 1)
        XCTAssertEqual(live.map(\.gain), [1])
        XCTAssertNil(routing.preferences["music"], "nothing left to remember")
        setPlaying(false)
        XCTAssertTrue(live.isEmpty, "released as soon as it can't be heard")
    }

    func testGoingBackToTheDefaultOutputKeepsTheVolume() {
        save(AppPreference(deviceUID: "headphones", volume: 0.3))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        routing.setDevice(nil, for: "music")
        XCTAssertEqual(live.map(\.device), [.speakers])
        XCTAssertEqual(live[0].gain, 0.3)
        routing.forget("music")
        XCTAssertNil(routing.preferences["music"])
    }

    func testDefaultOutputAtFullVolumeIsLeftToMacOS() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        routing.setDevice(nil, for: "music")
        XCTAssertTrue(live.isEmpty)
    }

    // MARK: Setting up apps in advance

    private var listed: [AppEntry] {
        AppEntry.list(processes: services.processStore.processes, preferences: routing.preferences, locate: { _ in nil })
    }

    func testAppCanBeSetUpBeforeItPlays() {
        launch()
        routing.add("music", name: "Music")
        XCTAssertEqual(listed.map(\.name), ["Music"])
        XCTAssertTrue(routes.isEmpty)
        routing.setDevice(.headphones, for: "music")
        routing.setVolume(0.3, for: "music")

        services.routing.shutDown()
        launch()
        XCTAssertEqual(listed, [AppEntry(id: "music", name: "Music", bundleURL: nil, isPlaying: false)])
        processes.add(100, pid: 1, app: "music", playing: true)
        processes.list.fire()
        scheduler.advance(by: 0.5)
        XCTAssertEqual(live.map(\.device), [.headphones])
        XCTAssertEqual(live[0].gain, 0.3)
        XCTAssertEqual(listed.map(\.isPlaying), [true], "listed once")

        routing.forget("music")
        XCTAssertTrue(live.isEmpty)
    }

    func testRowStaysWhileThePanelIsOpen() {
        processes.add(100, pid: 1, app: "music", playing: false)
        save(AppPreference(volume: 0.95))
        launch()
        let open = Set(listed.map(\.id))
        XCTAssertEqual(open, ["music"])
        routing.setVolume(1, for: "music")
        XCTAssertTrue(listed.isEmpty, "at 100% there's nothing left to remember")
        let kept = AppEntry.list(processes: services.processStore.processes, preferences: routing.preferences, keeping: open, locate: { _ in nil })
        XCTAssertEqual(kept.map(\.id), ["music"])
        XCTAssertEqual(AppEntry.list(processes: [], preferences: [:], keeping: open, locate: { _ in nil }), [], "but not once it quits")
    }

    func testAddingAnAppAsksForNothing() {
        permission.status = .notDetermined
        launch()
        routing.add("music", name: "Music")
        XCTAssertEqual(permission.requests, 0)
        routing.setVolume(0.5, for: "music")
        XCTAssertEqual(permission.requests, 1)
    }

    func testListPutsPlayingAppsFirstAndSkipsDeadProcessNumbers() {
        save(AppPreference(deviceUID: "headphones", appName: "Alarm"), for: "alarm")
        processes.add(100, pid: 1, app: "music", playing: true)
        processes.add(101, pid: 2, app: "idle", playing: false)
        launch()
        routing.setVolume(0.5, for: "pid:77")
        XCTAssertEqual(listed.map(\.name), ["music", "Alarm"])
    }

    func testPreferencesSavedWithFewerFieldsAreStillRead() {
        defaults.set(Data(#"{"music":{"deviceUID":"headphones","volume":0.4}}"#.utf8), forKey: AppPreferenceStore.key)
        XCTAssertEqual(AppPreferenceStore(defaults: defaults).load(), ["music": AppPreference(deviceUID: "headphones", volume: 0.4)])
    }

    // MARK: Slider

    func testSliderSticksToFullVolumeAndStepsToRoundValues() {
        XCTAssertEqual(FlatSlider.value(at: 0.66, in: 0...1.5), 1)
        XCTAssertEqual(FlatSlider.value(at: 2, in: 0...1.5), 1.5)
        XCTAssertEqual(FlatSlider.stepped(0.63, by: 1, in: 0...1), 0.65, accuracy: 0.0001)
        XCTAssertEqual(FlatSlider.stepped(0.63, by: -1, in: 0...1), 0.6, accuracy: 0.0001)
        XCTAssertEqual(FlatSlider.stepped(1, by: 1, in: 0...1), 1)
        var value: Float = 0
        for _ in 0..<20 { value = FlatSlider.stepped(value, by: 1, in: 0...1.5) }
        XCTAssertEqual(value, 1, "exactly: it decides whether the app needs a route")
        XCTAssertEqual(FlatSlider.stepped(0.02, by: -1, in: 0...1), 0)
    }

    // MARK: Formats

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

    func testOnlyVolumesThatCanBeSetAreShown() {
        let combined = OutputDevice(objectID: 50, uid: "combined", name: "Combined", transportType: kAudioDeviceTransportTypeAggregate)
        devices.list = [.speakers, combined]
        launch()
        services.panelVisibilityChanged(true)
        XCTAssertEqual(services.systemAudio.deviceVolumes, ["speakers": 0.5])
        XCTAssertNil(services.systemAudio.deviceMutes["combined"])
        devices.volumes["speakers"] = 0.7
        devices.volumeChanges.fire()
        scheduler.advance(by: 0.1)
        XCTAssertEqual(services.systemAudio.deviceVolumes["speakers"], 0.7)
    }

    func testOpeningPanelWithChangedOutputsReadsControlsOncePerDevice() {
        launch()
        devices.list = [.speakers, .monitor]
        devices.volumes["monitor"] = 0.6
        devices.mutes["monitor"] = true

        services.panelVisibilityChanged(true)

        XCTAssertEqual(devices.volumeReads, 2)
        XCTAssertEqual(devices.muteReads, 2)
        XCTAssertEqual(devices.volumeChanges.liveCount, 2)
        XCTAssertEqual(services.systemAudio.deviceVolumes, ["speakers": 0.5, "monitor": 0.6])
        XCTAssertEqual(services.systemAudio.deviceMutes, ["speakers": false, "monitor": true])

        changeDevices([.speakers, .monitor, .headphones])
        XCTAssertEqual(devices.volumeReads, 4, "the headphones have no volume to read")
        XCTAssertEqual(devices.muteReads, 5)
        XCTAssertEqual(devices.volumeChanges.liveCount, 3)
    }

    func testClosingPanelSkipsQueuedControlReads() {
        launch()
        services.panelVisibilityChanged(true)
        devices.volumes["speakers"] = 0.7
        devices.volumeChanges.fire()
        services.panelVisibilityChanged(false)

        scheduler.advance(by: 0.1)

        XCTAssertEqual(devices.volumeReads, 1)
        XCTAssertEqual(devices.muteReads, 2)
        XCTAssertEqual(devices.volumeChanges.liveCount, 0)
        services.panelVisibilityChanged(true)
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

    func testFailedStopPreventsRestartEvenAfterCleanupRetries() throws {
        var io = ProcessRouter.DeviceIO()
        try io.start { noErr }
        io.suspend { -50 }
        XCTAssertTrue(io.isRunning, "the device hasn't confirmed it stopped")
        io.suspend { noErr }
        XCTAssertFalse(io.isRunning)
        XCTAssertThrowsError(try io.start { XCTFail("must not restart this IOProc"); return noErr }) { error in
            guard case CoreAudioError.osStatus("AudioDeviceStop", -50) = error else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testFailedIdleStopReplacesRouteWithoutReleasingTheApp() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        let old = live[0]
        old.stopStatus = -50
        old.onStop = { [unowned self] in XCTAssertEqual(live.count, 1) }

        setPlaying(false)
        scheduler.advance(by: RoutingManager.idleGrace + 1)
        XCTAssertTrue(old.isStopped)
        XCTAssertEqual(live.count, 1)
        XCTAssertFalse(live[0].isRunning)

        setPlaying(true)
        XCTAssertEqual(routes.count, 2)
        XCTAssertEqual(old.starts, 1)
        XCTAssertTrue(live[0].isRunning)
        XCTAssertEqual(live[0].device?.uid, "headphones")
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

    func testDevicesGetTimeToComeBackAfterSleep() {
        save(AppPreference(deviceUID: "headphones", deviceName: "Headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        assertNeverReleased {
            routing.systemWillSleep()
            changeDevices([.speakers])
            routing.systemDidWake()
            scheduler.advance(by: RoutingManager.wakeGrace - 1)
            XCTAssertEqual(live.map(\.device), [nil])
            changeDevices([.speakers, .headphones])
        }
        XCTAssertEqual(live.map(\.device), [.headphones])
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

    /// macOS wakes in the background with the lid closed. The timer that covers for a lost
    /// notification can fire there, and the real one still has to count when it comes.
    func testWakingAfterABackgroundWakeStillRebuildsTheRoutes() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        routing.systemWillSleep()
        scheduler.advance(by: 30)
        let inBackground = routes.count
        routing.systemDidWake()
        XCTAssertEqual(routes.count, inBackground + 1)
        XCTAssertEqual(live.count, 1)
        XCTAssertTrue(live[0].isRunning)
    }

    /// The wait for a headset that is still away starts when someone opens the lid, not hours
    /// before in one of macOS's background wakes.
    func testWaitForAMissingDeviceStartsAtTheRealWake() {
        save(AppPreference(deviceUID: "headphones", volume: 0.2))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        routing.systemWillSleep()
        changeDevices([.speakers])
        for _ in 0..<2 { // Awake in the background for a while, twice.
            scheduler.advance(by: 60)
            routing.systemWillSleep()
        }
        scheduler.advance(by: 60)
        XCTAssertEqual(live.map(\.device), [.speakers])

        routing.systemDidWake()
        XCTAssertEqual(live.map(\.device), [nil], "silence, in case it comes back")
        scheduler.advance(by: RoutingManager.wakeGrace - 1)
        XCTAssertEqual(live.map(\.device), [nil])
        scheduler.advance(by: 1.1)
        XCTAssertEqual(live.map(\.device), [.speakers])
    }

    // MARK: Failures

    func testBrokenDeviceUsesTheChosenFallback() {
        devices.list = [.speakers, .headphones, .monitor]
        brokenDevices = ["headphones"]
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        XCTAssertTrue(live.isEmpty, "at 100%, macOS already plays it on the default output")

        routing.setFallback(.silence)
        XCTAssertEqual(live.map(\.device), [nil])
        routing.setFallback(.device(uid: "monitor", name: "Monitor"))
        XCTAssertEqual(live.map(\.device), [.monitor])
        XCTAssertEqual(live[0].gain, 1)
        guard case .failed = routing.states["music"] else { return XCTFail("\(routing.states)") }
    }

    func testBrokenDefaultOutputDoesNotMakeAQuietAppLoud() {
        brokenDevices = ["speakers"]
        save(AppPreference(volume: 0.2))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        XCTAssertEqual(live.map(\.device), [nil])
        advanceExpectingSilenceOrRoute(by: 120)
    }

    /// Checks after every step that something keeps the app quiet.
    private func advanceExpectingSilenceOrRoute(by interval: TimeInterval, file: StaticString = #filePath, line: UInt = #line) {
        for _ in 0..<Int(interval * 4) {
            scheduler.advance(by: 0.25)
            XCTAssertFalse(live.isEmpty, "macOS would play the app at full volume at \(scheduler.now)", file: file, line: line)
        }
    }

    func testMutedAppStaysSilentWhenItsDeviceFails() {
        configureRoute = { if $0.device != nil { $0.responds = false } }
        save(AppPreference(deviceUID: "headphones", isMuted: true))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        advanceExpectingSilenceOrRoute(by: 120)
        XCTAssertEqual(live.count, 1)
        XCTAssertNil(live[0].device, "silencing doesn't need any device")
        guard case .failed = routing.states["music"] else { return XCTFail("\(routing.states)") }
    }

    func testQuietAppKeepsItsVolumeOnTheDefaultOutputWhenItsDeviceFails() {
        brokenDevices = ["headphones"]
        save(AppPreference(deviceUID: "headphones", volume: 0.1))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        XCTAssertEqual(live.map(\.device?.uid), ["speakers"])
        XCTAssertEqual(live[0].gain, 0.1)
        advanceExpectingSilenceOrRoute(by: 120)
        XCTAssertTrue(live[0].isRunning)

        brokenDevices = []
        routing.setDevice(.headphones, for: "music")
        XCTAssertEqual(live.map(\.device?.uid), ["headphones"])
    }

    func testQuietAppIsSilencedWhenNoOutputWorks() {
        configureRoute = { if $0.device != nil { $0.responds = false } }
        save(AppPreference(deviceUID: "headphones", volume: 0.1))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        advanceExpectingSilenceOrRoute(by: 300)
        XCTAssertEqual(live.map(\.device), [nil])
        XCTAssertLessThan(routes.count, 20, "it doesn't keep trying outputs that don't work")
    }

    // MARK: Taps that lose their place

    private func playOnHeadphones() {
        save(AppPreference(deviceUID: "headphones", volume: 0.3))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        scheduler.advance(by: 20)
        XCTAssertEqual(routes.count, 1)
    }

    func testHeldRouteDoesNotDelayRepairOfTheNextTap() {
        playOnHeadphones()
        let held = live[0]
        held.stopStatus = -50
        silenceFailures = .max
        changeDevices([.speakers])
        XCTAssertTrue(held.isRunning, "the failed stop left the old route running")
        held.cutCount = RoutingManager.brokenTapCuts
        scheduler.advance(by: RoutingManager.tapCheckInterval)
        XCTAssertTrue(live.first === held)

        changeDevices([.speakers, .headphones])
        XCTAssertTrue(held.isStopped)
        let replacement = live[0]
        replacement.cutCount = RoutingManager.brokenTapCuts
        scheduler.advance(by: RoutingManager.tapCheckInterval)
        XCTAssertTrue(replacement.isStopped, "cuts on the held route must not consume the first repair")
        XCTAssertEqual(live.map(\.device), [.headphones])
    }

    func testTapThatGoesSilentAfterACutIsMadeAgain() {
        playOnHeadphones()
        for repairs in 1...10 {
            live[0].cutCount += 1
            live[0].isSilent = true
            live[0].level = 0
            scheduler.advance(by: 2)
            XCTAssertEqual(routes.count, 1 + repairs)
            XCTAssertEqual(live.map(\.device), [.headphones])
            XCTAssertEqual(live[0].gain, 0.3)
            XCTAssertTrue(live[0].isRunning)
            XCTAssertEqual(routing.states["music"], .active(deviceUID: "headphones"))
        }
    }

    /// The audio thread may be halfway through the buffer with the cut, which is yet to be counted
    /// as one more with sound.
    func testCutFoundInTheMiddleOfItsBufferIsNotForgotten() {
        for finishesLater in [false, true] {
            routes = []
            playOnHeadphones()
            live[0].cutCount += 1
            scheduler.advance(by: 1.01)
            XCTAssertEqual(routes.count, 1, "it's too soon to tell")
            if finishesLater { _ = live[0].soundCount } // Each reading counts one.
            live[0].isSilent = true
            live[0].level = 0
            scheduler.advance(by: 1)
            XCTAssertEqual(routes.count, 2, "finishes later: \(finishesLater)")
        }
    }

    /// The cut was found under the last of the sound, and then the app paused. On resuming it has
    /// its time to load, like after any other pause.
    func testCutFoundRightBeforeAPauseIsNotHeldAgainstTheApp() {
        playOnHeadphones()
        live[0].cutCount += 1
        scheduler.advance(by: 1.01)
        live[0].isSilent = true
        live[0].level = 0
        setPlaying(false)
        scheduler.advance(by: 5)
        setPlaying(true)
        scheduler.advance(by: RoutingManager.resumeSilence - 0.1)
        live[0].isSilent = false
        live[0].level = 0.5
        scheduler.advance(by: 20)
        XCTAssertEqual(routes.count, 1)
    }

    func testTapThatDeliversBitsOfSoundIsMadeAgain() {
        playOnHeadphones()
        live[0].cutCount += 12
        scheduler.advance(by: 1.01)
        XCTAssertEqual(routes.count, 2)
        scheduler.advance(by: 600)
        XCTAssertEqual(routes.count, 2, "now it sounds right")
    }

    func testAppThatReallySoundsChoppedIsLeftAlone() {
        playOnHeadphones()
        for _ in 0..<600 {
            live[0].cutCount += 5
            scheduler.advance(by: 1)
        }
        XCTAssertEqual(routes.count, 1 + RoutingManager.repairDelays.count)
    }

    /// Nobody noticed a cut, but it's better to be sure. And the new tap may be no better.
    func testLongSilenceIsCheckedNowAndThen() {
        playOnHeadphones()
        configureRoute = { ($0.isSilent, $0.level) = (true, 0) }
        live[0].isSilent = true
        live[0].level = 0
        scheduler.advance(by: 9)
        XCTAssertEqual(routes.count, 1)
        scheduler.advance(by: 3)
        XCTAssertEqual(routes.count, 2)
        XCTAssertEqual(routing.states["music"], .waitingForSound)
        scheduler.advance(by: 600)
        XCTAssertEqual(routes.count, 2 + 3 + 19, "after 5 s, after 10 twice, and every 30")
        XCTAssertEqual(live.map(\.device), [.headphones])
        XCTAssertEqual(routing.states["music"], .waitingForSound)
        live[0].isSilent = false
        live[0].level = 0.5
        scheduler.advance(by: 1)
        XCTAssertEqual(routing.states["music"], .active(deviceUID: "headphones"))
    }

    /// Every beep ends dead, and there's silence until the next one.
    func testAppThatBeepsIsMostlyLeftAlone() {
        playOnHeadphones()
        for _ in 0..<200 {
            live[0].cutCount += 1
            live[0].isSilent = true
            live[0].level = 0
            configureRoute = { ($0.isSilent, $0.level) = (true, 0) }
            scheduler.advance(by: 3)
        }
        XCTAssertLessThan(routes.count, 25, "in ten minutes")
    }

    func testPausesAndLooseCutsDoNotTouchTheRoute() {
        playOnHeadphones()
        // A cut every now and then, and the sound comes back.
        for _ in 0..<60 {
            live[0].cutCount += 1
            scheduler.advance(by: 10)
        }
        XCTAssertEqual(routes.count, 1)
        // It stops dead because the app stops playing.
        live[0].cutCount += 1
        setPlaying(false)
        scheduler.advance(by: 600)
        XCTAssertEqual(routes.count, 1)
        XCTAssertEqual(scheduler.pendingCount, 1, "only the safety refresh, nothing to look at while it's paused")
    }

    // MARK: When silencing fails too

    /// How long macOS plays the app at full volume while time goes by, to the hundredth.
    private func leak(over interval: TimeInterval) -> TimeInterval {
        var steps = live.isEmpty ? 1 : 0
        for _ in 0..<Int((interval * 100).rounded()) {
            scheduler.advance(by: 0.01)
            if live.isEmpty { steps += 1 }
        }
        return Double(steps) / 100
    }

    /// With nothing silencing the app yet, only a new attempt can. Each case starts an app that
    /// has to be quiet, with its device broken and that many failed attempts at silencing it.
    func testSilencingIsTriedAgainUntilItWorks() {
        let quiet: [(name: String, preference: AppPreference, fallback: FallbackOutput)] = [
            ("muted", AppPreference(deviceUID: "headphones", isMuted: true), .systemDefault),
            ("turned down", AppPreference(deviceUID: "headphones", volume: 0.1), .systemDefault),
            ("at 100%, silent fallback", AppPreference(deviceUID: "headphones"), .silence),
            ("missing device, silent fallback", AppPreference(deviceUID: "gone"), .silence),
        ]
        for (name, preference, fallback) in quiet {
            for (failures, expected) in [(0, 0), (1, 0), (2, 0.1), (3, 0.35), (6, 3.85), (40, 173.85)] {
                routes = []
                brokenDevices = ["headphones", "speakers"]
                silenceFailures = failures
                save(preference)
                AppPreferenceStore(defaults: defaults).saveFallback(fallback)
                processes.entries = [:]
                processes.add(100, pid: 1, app: "music", playing: true)
                launch()
                let leak = leak(over: 600)
                XCTAssertEqual(leak, expected, accuracy: 0.02, "\(name), \(failures) failures")
                XCTAssertEqual(live.map(\.device), [nil], "\(name), \(failures) failures")
                print("full volume for \(leak) s: \(name), \(failures) failed attempts at silencing it")
                routing.shutDown()
            }
        }
    }

    /// The route there was keeps the app quiet, even if its device doesn't work any more.
    func testNothingIsHeardIfSilencingFailsLater() {
        for preference in [AppPreference(deviceUID: "headphones", isMuted: true), AppPreference(deviceUID: "headphones", volume: 0.1)] {
            routes = []
            brokenDevices = []
            configureRoute = { _ in }
            save(preference)
            processes.entries = [:]
            processes.add(100, pid: 1, app: "music", playing: true)
            launch()
            scheduler.advance(by: 60)

            silenceFailures = .max
            brokenDevices = ["speakers"]
            configureRoute = { $0.responds = false }
            live.forEach { $0.responds = false }
            XCTAssertEqual(leak(over: 600), 0)
            XCTAssertTrue(live.allSatisfy { !$0.isRunning }, "nor from the broken device, should it wake up")
            XCTAssertLessThan(scheduler.pendingCount, 5)

            silenceFailures = 0
            XCTAssertEqual(leak(over: 10), 0)
            XCTAssertEqual(live.map(\.device), [nil])
            routing.shutDown()
        }
    }

    func testUnpluggingWithoutBeingAbleToSilenceIsNotHeard() {
        save(AppPreference(deviceUID: "headphones"))
        AppPreferenceStore(defaults: defaults).saveFallback(.silence)
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        scheduler.advance(by: 5)
        silenceFailures = .max
        changeDevices([.speakers])
        XCTAssertEqual(leak(over: 600), 0)

        silenceFailures = 0
        scheduler.advance(by: 5)
        XCTAssertEqual(live.map(\.device), [nil])
        changeDevices([.speakers, .headphones])
        scheduler.advance(by: 5)
        XCTAssertEqual(live.map(\.device), [.headphones])
        XCTAssertEqual(routing.states["music"], .active(deviceUID: "headphones"))
    }

    func testFailingToSilenceDoesNotKeepTheMacBusy() {
        silenceFailures = .max
        brokenDevices = ["headphones"]
        save(AppPreference(deviceUID: "headphones", isMuted: true))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        let before = silenceFailures
        scheduler.advance(by: 600)
        XCTAssertLessThan(before - silenceFailures, 130, "one attempt every five seconds")
    }

    func testShortSoundsAreNotTakenForABrokenDevice() {
        configureRoute = { $0.responds = false } // Too slow to answer before the sound ends.
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: false)
        launch()
        for _ in 0..<10 {
            setPlaying(true)
            scheduler.advance(by: 0.1)
            setPlaying(false)
            scheduler.advance(by: 60)
        }
        XCTAssertEqual(routing.states["music"], .active(deviceUID: "headphones"))
        XCTAssertEqual(live.count, 1)
        XCTAssertEqual(routes.count, 1)
    }

    func testDeviceThatStopsAskingForAudioIsNoticed() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        scheduler.advance(by: 60)
        XCTAssertEqual(routing.states["music"], .active(deviceUID: "headphones"))
        XCTAssertEqual(routes.count, 1)

        configureRoute = { $0.responds = false }
        live[0].responds = false
        scheduler.advance(by: 2 * RoutingManager.stallCheckInterval)
        guard case .failed = routing.states["music"] else { return XCTFail("\(routing.states)") }
    }

    // MARK: Apps that play on a multichannel device

    private func startOnReceiver() {
        devices.list = [.speakers, .headphones, .receiver]
        devices.defaultUID = "receiver"
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        processes.entries[100]?.outputs = [OutputDevice.receiver.objectID]
        launch()
    }

    func testOnlyMultichannelSourcesAreMixedHere() {
        startOnReceiver()
        XCTAssertEqual(live.map(\.source), [.receiver])

        changeDevices(devices.list, defaultUID: "speakers")
        processes.entries[100]?.outputs = [10]
        processes.activity.fire()
        scheduler.advance(by: 0.2)
        XCTAssertEqual(live.map(\.source), [nil])
        XCTAssertEqual(live.map(\.device), [.headphones])
    }

    func testPausingDoesNotRebuildTheRoute() {
        startOnReceiver()
        for _ in 0..<3 {
            setPlaying(false)
            scheduler.advance(by: 60)
            setPlaying(true)
        }
        XCTAssertEqual(routes.count, 1)
    }

    func testAppThatPicksItsOwnOutputIsTappedThere() {
        startOnReceiver()
        processes.entries[100]?.outputs = [10]
        processes.activity.fire()
        scheduler.advance(by: 0.2)
        XCTAssertEqual(live.map(\.source), [nil])
        XCTAssertEqual(routes.count, 2)
        setPlaying(false)
        XCTAssertEqual(routes.count, 2)
    }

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

    func testTryingAgainByHand() {
        creationError = CoreAudioError.osStatus("test", -50)
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        scheduler.advance(by: 600)
        creationError = nil
        scheduler.advance(by: 600)
        XCTAssertTrue(live.isEmpty)
        routing.retry("music")
        XCTAssertEqual(live.count, 1)
    }

    func testQuittingReleasesEveryApp() {
        save(AppPreference(deviceUID: "headphones"))
        processes.add(100, pid: 1, app: "music", playing: true)
        launch()
        routing.shutDown()
        XCTAssertTrue(live.isEmpty)
    }
}

@MainActor
final class PanelControlTests: XCTestCase {
    func testScrollRespectsDeviceAndBoostLimits() {
        XCTAssertEqual(FlatSlider.scrolled(0.99, delta: 1, precise: false, in: 0...1), 1)
        XCTAssertEqual(FlatSlider.scrolled(1.99, delta: 10, precise: true, in: 0...2), 2)
        XCTAssertEqual(FlatSlider.scrolled(0.01, delta: -1, precise: false, in: 0...2), 0)
        XCTAssertEqual(FlatSlider.scrolled(1, delta: -4, precise: true, in: 0...2), 0.99, accuracy: 0.0001)
    }

    func testScrollReturnsToUnityWithoutTrappingSmallSteps() {
        var gain: Float = 0.65
        for _ in 0..<140 { gain = FlatSlider.scrolled(gain, delta: 1, precise: true, in: 0...2) }
        XCTAssertEqual(gain, 1)
        XCTAssertFalse(AppPreference(volume: gain).needsRoute)
        for direction: CGFloat in [-1, 1] {
            var current = gain
            for _ in 0..<10 {
                let next = FlatSlider.scrolled(current, delta: direction * 0.001, precise: true, in: 0...2)
                XCTAssertGreaterThan(abs(next - 1), abs(current - 1))
                current = next
            }
        }
        XCTAssertEqual(FlatSlider.scrolled(1.01, delta: -1, precise: false, in: 0...2), 1)
        XCTAssertEqual(FlatSlider.scrolled(0.99, delta: 1, precise: false, in: 0...2), 1)
    }

    func testScrollDirectionAndVerticalListGestures() {
        var scroll = SliderScroll()
        for inverted in [true, false] {
            let up: CGFloat = inverted ? -2 : 2
            XCTAssertEqual(scroll.delta(x: 0, y: up, inverted: inverted, phase: [], horizontalOnly: false), 2)
            XCTAssertEqual(scroll.delta(x: -up, y: 0, inverted: inverted, phase: [], horizontalOnly: true), 2)
            XCTAssertNil(scroll.delta(x: 0, y: up, inverted: inverted, phase: .began, horizontalOnly: true))
            XCTAssertNil(scroll.delta(x: -up, y: 0, inverted: inverted, phase: .changed, horizontalOnly: true))
            XCTAssertEqual(scroll.delta(x: up, y: 0, inverted: inverted, phase: .began, horizontalOnly: true), -2)
        }
    }

    func testLEDsIgnoreSilenceAndSaturateAtFullScale() {
        XCTAssertEqual(LevelMeter.litCount(0.001), 0)
        XCTAssertEqual(LevelMeter.litCount(.nan), 0)
        XCTAssertEqual(LevelMeter.litCount(0.002), 1)
        XCTAssertEqual(LevelMeter.litCount(0.01), 4)
        XCTAssertEqual(LevelMeter.litCount(0.02), 6)
        XCTAssertEqual(LevelMeter.litCount(0.05), 8)
        XCTAssertEqual(LevelMeter.litCount(0.1), 9)
        XCTAssertEqual(LevelMeter.litCount(0.25), 11)
        XCTAssertEqual(LevelMeter.litCount(2), 14)
    }

    func testMeterAttacksImmediatelyAndDecaysWhenCallbacksStop() {
        var meter = LevelMeter.Envelope()
        meter.update((0.1, 1))
        XCTAssertEqual(meter.count, 0)
        meter.update((0.1, 2))
        XCTAssertEqual(meter.count, 9)
        meter.update((0.1, 2))
        XCTAssertEqual(meter.count, 8)
        for _ in 0..<10 { meter.update((0.1, 2)) }
        XCTAssertEqual(meter.count, 0)
        meter.update((1, 3))
        XCTAssertEqual(meter.count, 14)
        meter.update(nil)
        XCTAssertEqual(meter.count, 0)
    }
}
