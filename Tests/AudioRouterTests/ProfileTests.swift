import CoreAudio
import XCTest

/// Profiles wired to the real routing and microphone controllers, with fake devices.
@MainActor
final class ProfileTests: XCTestCase {
    private let scheduler = ManualScheduler()
    private let processes = FakeProcessSource()
    private let devices = FakeDeviceSource()
    private let inputs = FakeInputSource()
    private let defaults = MemoryDefaults()
    private let builtIn = InputDevice(objectID: 50, uid: "mac", name: "MacBook Microphone")
    private let usb = InputDevice(objectID: 60, uid: "usb", name: "USB Microphone")
    private var routes: [FakeRoute] = []
    private var services: AppServices!

    private var profiles: ProfileController { services.profiles }
    private var routing: RoutingManager { services.routing }
    private var microphone: MicrophoneController { services.microphone }
    private var store: AppPreferenceStore { AppPreferenceStore(defaults: defaults) }
    private func route(_ app: String) -> FakeRoute? { routes.last { $0.process.id == app && !$0.isStopped } }

    /// What the panel would show, having listed `keeping` since it opened.
    private func panelList(keeping: Set<String> = []) -> [AppEntry] {
        AppEntry.list(processes: services.processStore.processes, preferences: routing.preferences, keeping: keeping) { _ in nil }
    }
    private var list: [AppEntry] { panelList() }

    override func setUp() async throws {
        devices.list = [.speakers, .headphones]
        devices.defaultUID = "speakers"
        inputs.list = [builtIn, usb]
        inputs.currentID = builtIn.objectID
        processes.add(100, pid: 1, app: "music", playing: true)
        processes.add(101, pid: 2, app: "chat", playing: true)
    }

    private func launch() {
        services = AppServices(
            processStore: AudioProcessStore(source: processes, scheduler: scheduler),
            systemAudio: SystemAudioController(source: devices, alert: FakeAlertVolume(), scheduler: scheduler, store: store),
            microphone: MicrophoneController(source: inputs, scheduler: scheduler, store: store),
            routing: RoutingManager(store: store, permission: FakePermission(.authorized), scheduler: scheduler) { [unowned self] process, device, source, gain, _ in
                let route = FakeRoute(process: process, device: device, source: source, gain: gain)
                routes.append(route)
                return route
            },
            profileStore: store,
            scheduler: scheduler
        )
        services.start()
    }

    private func connect(_ list: [OutputDevice], wait: TimeInterval = 0.2) {
        devices.list = list
        devices.deviceChanges.fire()
        scheduler.advance(by: wait)
    }

    /// Starts with "Desk" linked to the monitor, which isn't connected: music on it at 40%.
    private func launchWithLinkedProfile(others: [AudioProfile] = []) {
        let desk = AudioProfile(name: "Desk", apps: ["music": AppPreference(deviceUID: "monitor", deviceName: "Monitor", volume: 0.4)],
                                trigger: .init(uid: "monitor", name: "Monitor"))
        store.saveProfiles(ProfileLibrary(profiles: [desk] + others))
        launch()
    }

    private var deskIsApplied: Bool { routing.preference(for: "music").deviceUID == "monitor" }

    // MARK: From before the equalizer

    /// Written by the code of #25, the first with profiles, and byte for byte the same by that of #34.
    private static let beforeEqualizer = #"{"lastAppliedID":"11111111-1111-1111-1111-111111111111","profiles":[{"apps":{"chat":{"appName":"Chat","isMuted":true,"isPinned":false,"volume":1},"music":{"appName":"Music","deviceName":"Headphones","deviceUID":"headphones","isMuted":false,"isPinned":false,"volume":0.5}},"id":"11111111-1111-1111-1111-111111111111","microphone":{"locked":{"_0":{"name":"USB Microphone","uid":"usb"}}},"name":"Desk","trigger":{"name":"Headphones","uid":"headphones"}},{"apps":{},"id":"22222222-2222-2222-2222-222222222222","microphone":{"followSystem":{}},"name":"Home"}],"version":1}"#

    /// What #34 added is kept apart from the profiles: the volume of each device and the keys.
    func testProfilesFromBeforeTheEqualizerStillOpen() throws {
        for hasDeviceVolumes in [false, true] {
            let data = Data(Self.beforeEqualizer.utf8)
            defaults.set(data, forKey: AppPreferenceStore.profilesKey)
            defaults.set(Data(#"{"music":{"appName":"Music","deviceName":"Headphones","deviceUID":"headphones","isMuted":false,"isPinned":false,"volume":0.5}}"#.utf8), forKey: AppPreferenceStore.key)
            defaults.set(["music": "headphones"], forKey: AppPreferenceStore.legacyKey)
            if hasDeviceVolumes {
                defaults.set(Data(#"{"headphones":{"isMuted":false,"volume":0.5}}"#.utf8), forKey: AppPreferenceStore.softwareVolumesKey)
                defaults.set(true, forKey: AppPreferenceStore.volumeKeysKey)
            }
            XCTAssertTrue(ProfileLibrary.isFullyReadable(data))
            routes = []
            launch()
            XCTAssertEqual(profiles.profiles.map(\.name), ["Desk", "Home"])
            XCTAssertEqual(profiles.profiles.map(\.microphone), [.locked(.init(uid: "usb", name: "USB Microphone")), .followSystem])
            XCTAssertEqual(profiles.profiles[0].trigger?.uid, "headphones")
            XCTAssertEqual(profiles.profiles[0].apps["chat"], AppPreference(appName: "Chat", isMuted: true))

            profiles.apply(profiles.profiles[0].id)
            XCTAssertEqual(profiles.active?.name, "Desk")
            XCTAssertEqual(route("music")?.device, .headphones)
            XCTAssertEqual(route("music")?.gain, hasDeviceVolumes ? 0.125 : 0.5)
            XCTAssertEqual(route("music")?.equalizerGains, EqualizerSettings.flat)
            XCTAssertEqual(route("chat")?.gain, 0)

            XCTAssertNil(defaults.data(forKey: AppPreferenceStore.unreadableProfilesKey), "nothing was lost when saving them again")
            XCTAssertEqual(store.loadProfiles().profiles, profiles.profiles)
            routing.shutDown()
        }
    }

    /// They say nothing about the equalizer, so they can't undo one set up since.
    func testProfilesFromBeforeTheEqualizerLeaveItAlone() {
        defaults.set(Data(Self.beforeEqualizer.utf8), forKey: AppPreferenceStore.profilesKey)
        launch()
        let bass = EqualizerSettings(.bass), desk = profiles.profiles[0].id
        routing.setEqualizer(bass, for: "music")
        profiles.apply(desk)
        XCTAssertEqual(route("music")?.device, .headphones)
        XCTAssertEqual(route("music")?.equalizerGains, bass.gains)
        XCTAssertEqual(profiles.active?.id, desk)

        profiles.update(desk, apps: list)
        routing.setEqualizer(EqualizerSettings(), for: "music")
        XCTAssertNil(profiles.active, "updated, it has one of its own")
        profiles.apply(desk)
        XCTAssertEqual(route("music")?.equalizerGains, bass.gains)
    }

    // MARK: Saving

    func testProfilesSurviveRelaunch() throws {
        launch()
        routing.setDevice(.headphones, for: "music")
        routing.setVolume(0.3, for: "music")
        routing.toggleMute(for: "chat")
        microphone.lock(to: usb)
        profiles.saveCurrent(as: "  Work ", apps: list)
        let id = try XCTUnwrap(profiles.profiles.first?.id)
        profiles.setTrigger(.init(uid: "monitor", name: "Monitor"), for: id)
        let saved = profiles.profiles

        launch()
        XCTAssertEqual(profiles.profiles, saved)
        XCTAssertEqual(profiles.active?.id, id)
        let work = try XCTUnwrap(profiles.profiles.first)
        XCTAssertEqual(work.name, "Work")
        XCTAssertEqual(work.apps["music"], AppPreference(deviceUID: "headphones", deviceName: "Headphones", appName: "music", volume: 0.3))
        XCTAssertEqual(work.apps["chat"]?.isMuted, true)
        XCTAssertEqual(work.microphone, .locked(.init(uid: "usb", name: "USB Microphone")))
        XCTAssertEqual(work.trigger?.uid, "monitor")
    }

    func testSavingIncludesPlayingAppsWithoutChangesButNotProcessNumbers() {
        processes.add(102, pid: 3, app: "pid:3", playing: true)
        processes.add(103, pid: 4, app: "quiet", playing: false)
        launch()
        routing.toggleMute(for: "pid:3")
        profiles.saveCurrent(as: "All", apps: list)
        XCTAssertEqual(Set(profiles.profiles[0].apps.keys), ["music", "chat"])
        XCTAssertNil(profiles.profiles[0].microphone)
    }

    func testNothingToSave() {
        processes.entries = [:]
        launch()
        XCTAssertFalse(profiles.canSave(list))
        microphone.lock(to: usb)
        XCTAssertTrue(profiles.canSave(list))
    }

    func testNamesAreNeverBlankOrRepeated() {
        launch()
        profiles.saveCurrent(as: " \n", apps: list)
        XCTAssertTrue(profiles.profiles.isEmpty)
        for name in ["Work", "work", "Work", "Home"] { profiles.saveCurrent(as: name, apps: list) }
        XCTAssertEqual(profiles.profiles.map(\.name), ["Work", "work 2", "Work 3", "Home"])
        let home = profiles.profiles[3].id
        profiles.rename(home, to: "WORK")
        XCTAssertEqual(profiles.profiles[3].name, "WORK 4")
        profiles.rename(home, to: "  ")
        XCTAssertEqual(profiles.profiles[3].name, "WORK 4")
        profiles.rename(profiles.profiles[0].id, to: "WORK")
        XCTAssertEqual(profiles.profiles[0].name, "WORK", "its own name isn't taken")
    }

    func testUpdateKeepsNameAndTriggerAndDeleteOnlyRemovesTheProfile() {
        launchWithLinkedProfile()
        let id = profiles.profiles[0].id
        routing.setVolume(0.7, for: "chat")
        profiles.update(id, apps: list)
        XCTAssertEqual(profiles.profiles[0].name, "Desk")
        XCTAssertEqual(profiles.profiles[0].trigger?.uid, "monitor")
        XCTAssertEqual(profiles.profiles[0].apps["chat"]?.volume, 0.7)
        XCTAssertNil(profiles.profiles[0].apps["music"]?.deviceUID)
        XCTAssertEqual(profiles.active?.id, id)

        profiles.delete(id)
        XCTAssertEqual(store.loadProfiles().profiles, [])
        XCTAssertNil(profiles.active)
        XCTAssertEqual(routing.preference(for: "chat").volume, 0.7)
    }

    func testUnreadableProfilesAreSkippedAndKeptAside() throws {
        let good = try JSONEncoder().encode(AudioProfile(name: "Good"))
        let data = Data(#"{"version":2,"profiles":[{"name":5},\#(String(decoding: good, as: UTF8.self))]}"#.utf8)
        defaults.set(data, forKey: AppPreferenceStore.profilesKey)
        launch()
        XCTAssertEqual(profiles.profiles.map(\.name), ["Good"])
        XCTAssertNil(defaults.data(forKey: AppPreferenceStore.unreadableProfilesKey), "reading changes nothing")
        profiles.saveCurrent(as: "New", apps: list)
        profiles.saveCurrent(as: "Newer", apps: list)
        XCTAssertEqual(defaults.data(forKey: AppPreferenceStore.unreadableProfilesKey), data)
        XCTAssertEqual(store.loadProfiles().profiles.map(\.name), ["Good", "New", "Newer"])
    }

    func testCorruptDataIsInertAndSavedDataHasAVersion() throws {
        defaults.set(Data("broken".utf8), forKey: AppPreferenceStore.profilesKey)
        launch()
        XCTAssertTrue(profiles.profiles.isEmpty)
        profiles.saveCurrent(as: "One", apps: list)
        let data = try XCTUnwrap(defaults.data(forKey: AppPreferenceStore.profilesKey))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1)
        XCTAssertTrue(ProfileLibrary.isFullyReadable(data))
    }

    // MARK: Applying

    func testApplyingRestoresRoutesDefaultsAndMicrophone() {
        launch()
        routing.setDevice(.headphones, for: "music")
        routing.setVolume(0.3, for: "music")
        microphone.lock(to: usb)
        profiles.saveCurrent(as: "Work", apps: list)
        let work = profiles.profiles[0].id

        routing.setDevice(.speakers, for: "music")
        routing.setVolume(1.2, for: "music")
        routing.toggleMute(for: "chat")
        microphone.lock(to: nil)
        XCTAssertNil(profiles.active, "changing something leaves the profile")

        profiles.apply(work)
        XCTAssertEqual(route("music")?.device?.uid, "headphones")
        XCTAssertEqual(route("music")?.gain, 0.3)
        XCTAssertNil(routing.preferences["chat"], "it had no changes when the profile was saved")
        XCTAssertEqual(microphone.lockState, .locked)
        XCTAssertEqual(microphone.current, usb)
        XCTAssertEqual(profiles.active?.id, work)
        XCTAssertEqual(store.load()["music"]?.deviceUID, "headphones")
    }

    func testAppsOutsideTheProfileAndPinnedOnesAreKept() {
        launchWithLinkedProfile()
        routing.toggleMute(for: "chat")
        routing.add("music", name: "Music")
        profiles.apply(profiles.profiles[0].id)
        XCTAssertTrue(routing.preference(for: "chat").isMuted)
        XCTAssertTrue(routing.preference(for: "music").isPinned)
    }

    func testClosedAppsAreRoutedWhenTheyOpen() {
        let profile = AudioProfile(name: "Game", apps: ["game": AppPreference(deviceUID: "headphones", appName: "Game", volume: 0.5)])
        store.saveProfiles(ProfileLibrary(profiles: [profile]))
        launch()
        profiles.apply(profile.id)
        XCTAssertNil(route("game"))
        processes.add(105, pid: 9, app: "game", playing: true)
        processes.list.fire()
        scheduler.advance(by: 0.5)
        XCTAssertEqual(route("game")?.device?.uid, "headphones")
        XCTAssertEqual(route("game")?.gain, 0.5)
    }

    func testMicrophoneIsOnlyTouchedIfTheProfileSaysSo() {
        launchWithLinkedProfile()
        let id = profiles.profiles[0].id
        microphone.lock(to: usb)
        profiles.apply(id)
        XCTAssertTrue(microphone.preference.enabled)
        profiles.setMicrophone(.followSystem, for: id)
        profiles.apply(id)
        XCTAssertFalse(microphone.preference.enabled)
    }

    func testMissingDevicesAreReportedAndUsedWhenTheyConnect() {
        let profile = AudioProfile(name: "Studio", apps: [
            "music": AppPreference(deviceUID: "monitor", deviceName: "Monitor", volume: 0.4),
            "chat": AppPreference(deviceUID: "headphones", deviceName: "Headphones"),
        ], microphone: .locked(.init(uid: "studio", name: "Studio Mic")))
        store.saveProfiles(ProfileLibrary(profiles: [profile]))
        launch()
        routing.setDevice(.headphones, for: "chat")
        let chat = route("chat")

        profiles.apply(profile.id)
        XCTAssertEqual(profiles.missingDevices(in: profile), ["Monitor", "Studio Mic"])
        XCTAssertTrue(chat === route("chat"), "a route that was already right isn't cut")
        XCTAssertEqual(route("music")?.device?.uid, "speakers")
        XCTAssertEqual(route("music")?.gain, 0.4)
        XCTAssertEqual(microphone.lockState, .disconnected)
        XCTAssertEqual(microphone.current, builtIn)

        inputs.list.append(InputDevice(objectID: 70, uid: "studio", name: "Studio Mic"))
        inputs.changes.fire()
        connect([.speakers, .headphones, .monitor], wait: 2)
        XCTAssertEqual(profiles.missingDevices(in: profile), [])
        XCTAssertEqual(route("music")?.device?.uid, "monitor")
        XCTAssertEqual(microphone.lockState, .locked)
        XCTAssertEqual(profiles.active?.id, profile.id)
    }

    // MARK: Applying by itself

    func testConnectingTheDeviceAppliesItsProfileOnceItSettles() {
        launchWithLinkedProfile()
        connect([.speakers, .headphones, .monitor], wait: 1)
        XCTAssertFalse(deskIsApplied)
        scheduler.advance(by: 1)
        XCTAssertTrue(deskIsApplied)
        XCTAssertEqual(route("music")?.device?.uid, "monitor")
        XCTAssertEqual(profiles.active?.name, "Desk")
    }

    func testDevicesAlreadyThereAtLaunchOrWhenLinkedDontApplyAnything() {
        devices.list.append(.monitor)
        launchWithLinkedProfile()
        scheduler.advance(by: 20)
        XCTAssertFalse(deskIsApplied)
        profiles.setTrigger(.init(uid: "headphones", name: "Headphones"), for: profiles.profiles[0].id)
        scheduler.advance(by: 20)
        XCTAssertFalse(deskIsApplied)
    }

    func testAnEmptyFirstListIsNotADisconnection() {
        devices.list = []
        launchWithLinkedProfile()
        connect([.speakers, .monitor], wait: 20)
        XCTAssertFalse(deskIsApplied)
    }

    func testABounceDoesNotUndoLaterChangesButReconnectingApplies() {
        launchWithLinkedProfile()
        connect([.speakers, .headphones, .monitor], wait: 3)
        XCTAssertTrue(deskIsApplied)
        routing.setDevice(.headphones, for: "music")

        for _ in 0..<10 {
            connect([.speakers, .headphones], wait: 3)
            connect([.speakers, .headphones, .monitor], wait: 3)
        }
        XCTAssertFalse(deskIsApplied)

        connect([.speakers, .headphones], wait: 11)
        connect([.speakers, .headphones, .monitor], wait: 3)
        XCTAssertTrue(deskIsApplied)
    }

    func testAnUnstableConnectionWaitsUntilItHolds() {
        launchWithLinkedProfile()
        for _ in 0..<5 {
            connect([.speakers, .headphones, .monitor], wait: 0.8)
            connect([.speakers, .headphones], wait: 0.8)
        }
        scheduler.advance(by: 5)
        XCTAssertFalse(deskIsApplied)
        connect([.speakers, .headphones, .monitor], wait: 3)
        XCTAssertTrue(deskIsApplied, "it never got to apply, so it's still a new connection")
    }

    func testApplyingAndLaterNotificationsDontApplyAgain() {
        launchWithLinkedProfile()
        connect([.speakers, .headphones, .monitor], wait: 3)
        routing.setVolume(0.9, for: "music")
        let writes = inputs.writes.count
        for _ in 0..<20 {
            devices.deviceChanges.fire()
            devices.formatChanges.fire()
            scheduler.advance(by: 1)
        }
        XCTAssertEqual(routing.preference(for: "music").volume, 0.9)
        XCTAssertEqual(inputs.writes.count, writes)
    }

    func testChangingSomethingByHandWhileItSettlesWins() {
        launchWithLinkedProfile()
        connect([.speakers, .headphones, .monitor])
        routing.setDevice(.headphones, for: "music")
        scheduler.advance(by: 20)
        XCTAssertEqual(routing.preference(for: "music").deviceUID, "headphones")
    }

    func testApplyingAnotherProfileWhileItSettlesWins() {
        let quiet = AudioProfile(name: "Quiet", apps: ["music": AppPreference()])
        launchWithLinkedProfile(others: [quiet])
        connect([.speakers, .headphones, .monitor])
        profiles.apply(quiet.id)
        scheduler.advance(by: 20)
        XCTAssertFalse(deskIsApplied)
        XCTAssertEqual(profiles.active?.id, quiet.id)
    }

    func testADeviceBelongsToOneProfileAndSeveralAtOnceApplyTheFirst() {
        let other = AudioProfile(name: "TV", apps: ["music": AppPreference(deviceUID: "receiver")],
                                 trigger: .init(uid: "receiver", name: "HDMI receiver"))
        launchWithLinkedProfile(others: [other])
        connect([.speakers, .receiver, .monitor], wait: 5)
        XCTAssertTrue(deskIsApplied)

        profiles.setTrigger(.init(uid: "monitor", name: "Monitor"), for: other.id)
        XCTAssertEqual(profiles.profiles.map { $0.trigger?.uid }, [nil, "monitor"])
        profiles.setTrigger(nil, for: other.id)
        connect([.speakers], wait: 20)
        connect([.speakers, .receiver, .monitor], wait: 5)
        XCTAssertEqual(profiles.active?.name, "Desk", "nothing is linked any more")
    }

    // MARK: Sleep

    func testDevicesComingBackAfterSleepDontUndoChanges() {
        launchWithLinkedProfile()
        connect([.speakers, .headphones, .monitor], wait: 3)
        routing.setDevice(.headphones, for: "music")
        services.willSleep()
        connect([.speakers], wait: 30)
        services.didWake()
        scheduler.advance(by: 12)
        connect([.speakers, .headphones, .monitor], wait: 5)
        XCTAssertFalse(deskIsApplied)
    }

    func testADeviceConnectedDuringSleepAppliesOnWaking() {
        launchWithLinkedProfile()
        services.willSleep()
        connect([.speakers, .headphones, .monitor], wait: 5)
        scheduler.sleep(for: 3600)
        XCTAssertFalse(deskIsApplied)
        services.didWake()
        scheduler.advance(by: 3)
        XCTAssertTrue(deskIsApplied)
    }

    func testSleepingWhileItSettlesOnlyPutsItOff() {
        launchWithLinkedProfile()
        connect([.speakers, .headphones, .monitor])
        services.willSleep()
        scheduler.advance(by: 5)
        scheduler.sleep(for: 3600)
        XCTAssertFalse(deskIsApplied)
        services.didWake()
        scheduler.advance(by: 3)
        XCTAssertTrue(deskIsApplied)
    }

    func testReconnectingAfterANightAsleepApplies() {
        launchWithLinkedProfile()
        connect([.speakers, .headphones, .monitor], wait: 3)
        routing.setDevice(.headphones, for: "music")
        connect([.speakers, .headphones])
        services.willSleep()
        scheduler.sleep(for: 8 * 3600)
        services.didWake()
        connect([.speakers, .headphones, .monitor], wait: 3)
        XCTAssertTrue(deskIsApplied)
    }

    func testALostWakeNotificationDoesNotBlockProfiles() {
        launchWithLinkedProfile()
        services.willSleep()
        connect([.speakers, .headphones, .monitor])
        scheduler.advance(by: ProfileController.missedWakeTimeout + 2)
        XCTAssertTrue(deskIsApplied, "connected during sleep")

        routing.setDevice(.headphones, for: "music")
        connect([.speakers, .headphones], wait: 11)
        connect([.speakers, .headphones, .monitor], wait: 3)
        XCTAssertTrue(deskIsApplied, "connected afterwards")
    }

    func testAWakeInTheBackgroundDoesNotMakeDevicesLookNew() {
        launchWithLinkedProfile()
        connect([.speakers, .headphones, .monitor], wait: 3)
        routing.setDevice(.headphones, for: "music")
        for returnsFirst in [false, true] {
            services.willSleep()
            connect([.speakers, .headphones], wait: ProfileController.missedWakeTimeout + 1)
            scheduler.sleep(for: 3600)
            if returnsFirst { connect([.speakers, .headphones, .monitor]) }
            services.didWake()
            connect([.speakers, .headphones, .monitor], wait: 5)
            XCTAssertFalse(deskIsApplied)
        }
    }

    // MARK: Microphone

    private func launchWithLinkedMicrophone(_ choice: AudioProfile.Microphone) {
        inputs.mutes = [builtIn.uid: false, usb.uid: false]
        launchWithLinkedProfile()
        profiles.setMicrophone(choice, for: profiles.profiles[0].id)
    }

    func testClosingPanelClearsOnlyTheMuteNoticeItDisplayed() throws {
        launchWithLinkedMicrophone(.locked(.init(uid: usb.uid, name: usb.name)))
        microphone.toggleMute()
        scheduler.advance(by: 1)
        connect([.speakers, .headphones, .monitor], wait: 3)
        let id = try XCTUnwrap(profiles.keptMuted?.id)

        profiles.dismissNotice(shownFor: nil)
        XCTAssertEqual(profiles.keptMuted?.id, id, "The panel closed before showing the notice")
        profiles.dismissNotice(shownFor: UUID())
        XCTAssertEqual(profiles.keptMuted?.id, id, "A different notice was shown")
        profiles.dismissNotice(shownFor: id)
        XCTAssertNil(profiles.keptMuted)
        XCTAssertEqual(microphone.muted, true)
    }

    func testApplyingByItselfNeverUnmutes() {
        launchWithLinkedMicrophone(.locked(.init(uid: usb.uid, name: usb.name)))
        microphone.toggleMute()
        scheduler.advance(by: 1)
        connect([.speakers, .headphones, .monitor], wait: 3)
        XCTAssertTrue(deskIsApplied, "the apps are")
        XCTAssertEqual(microphone.current, builtIn)
        XCTAssertEqual(microphone.muted, true)
        XCTAssertFalse(microphone.preference.enabled)
        XCTAssertEqual(profiles.keptMuted?.name, "Desk")

        profiles.apply(profiles.profiles[0].id)
        XCTAssertEqual(microphone.current, usb, "by hand it's what was asked for")
        XCTAssertNil(profiles.keptMuted)
    }

    func testApplyingByItselfRemembersTheMuteAfterMacOSChangesTheInput() {
        launchWithLinkedMicrophone(.locked(.init(uid: usb.uid, name: usb.name)))
        microphone.toggleMute()
        let headset = InputDevice(objectID: 80, uid: "headset", name: "Headset")
        inputs.list.append(headset)
        inputs.currentID = headset.objectID
        inputs.changes.fire()
        connect([.speakers, .headphones, .monitor], wait: 3)
        XCTAssertEqual(inputs.writes, [])
        XCTAssertEqual(profiles.keptMuted?.name, "Desk")
    }

    func testApplyingByItselfDoesNotUnlockWhileMuted() {
        launchWithLinkedMicrophone(.followSystem)
        microphone.lock(to: builtIn)
        microphone.toggleMute()
        connect([.speakers, .headphones, .monitor], wait: 3)
        XCTAssertEqual(microphone.lockState, .locked)
    }

    func testApplyingByItselfChangesTheMicrophoneIfNobodyIsUnmuted() {
        launchWithLinkedMicrophone(.locked(.init(uid: usb.uid, name: usb.name)))
        connect([.speakers, .headphones, .monitor], wait: 3)
        XCTAssertEqual(microphone.current, usb)

        // Going from one muted microphone to another that is muted too opens nothing.
        microphone.lock(to: builtIn)
        inputs.mutes = [builtIn.uid: true, usb.uid: true]
        inputs.muteChanges.fire()
        connect([.speakers], wait: 12)
        connect([.speakers, .monitor], wait: 3)
        XCTAssertEqual(microphone.current, usb)
        XCTAssertNil(profiles.keptMuted)
    }

    func testUpdatingWithoutALockKeepsWhatTheProfileDoesWithTheMicrophone() {
        launchWithLinkedMicrophone(.followSystem)
        let id = profiles.profiles[0].id
        profiles.update(id, apps: list)
        XCTAssertEqual(profiles.profiles[0].microphone, .followSystem)
        microphone.lock(to: usb)
        profiles.update(id, apps: list)
        XCTAssertEqual(profiles.profiles[0].microphone, .locked(.init(uid: usb.uid, name: usb.name)))
    }

    func testOnlyTheLockCountsAsChangingTheMicrophoneWhileItSettles() {
        launchWithLinkedMicrophone(.locked(.init(uid: builtIn.uid, name: builtIn.name)))
        connect([.speakers, .headphones, .monitor])
        microphone.setShortcut(.controlShiftCommandM)
        scheduler.advance(by: 3)
        XCTAssertTrue(deskIsApplied)

        routing.setDevice(.headphones, for: "music")
        connect([.speakers, .headphones], wait: 12)
        connect([.speakers, .headphones, .monitor])
        microphone.lock(to: usb)
        scheduler.advance(by: 3)
        XCTAssertFalse(deskIsApplied)
    }

    // MARK: The panel's list and applying by hand

    func testAppsPausedWhileThePanelIsOpenAreSavedAndUpdated() {
        launch()
        let listed = Set(list.map(\.id))
        processes.entries[101]?.playing = false
        processes.activity.fire()
        scheduler.advance(by: 0.5)
        let shown = panelList(keeping: listed)
        XCTAssertEqual(Set(list.map(\.id)), ["music"])
        profiles.saveCurrent(as: "Open", apps: shown)
        XCTAssertEqual(Set(profiles.profiles[0].apps.keys), ["music", "chat"])
        profiles.update(profiles.profiles[0].id, apps: shown)
        XCTAssertEqual(Set(profiles.profiles[0].apps.keys), ["music", "chat"])
    }

    func testUpdatingFromSettingsKeepsPausedAppsWithDefaultVolume() {
        launch()
        let panel = PanelAppList(listedIDs: Set(list.map(\.id)))
        profiles.saveCurrent(as: "Open", apps: list)
        processes.entries[101]?.playing = false
        processes.activity.fire()
        scheduler.advance(by: 0.5)
        XCTAssertNil(routing.preferences["chat"])
        XCTAssertFalse(list.contains { $0.id == "chat" })

        let settingsApps = panel.entries(processes: services.processStore.processes, preferences: routing.preferences)
        profiles.update(profiles.profiles[0].id, apps: settingsApps)
        XCTAssertEqual(profiles.profiles[0].apps["chat"]?.volume, 1)
    }

    func testApplyingByHandUsesADeviceThatHasJustConnected() {
        launchWithLinkedProfile()
        connect([.speakers, .headphones, .monitor])
        profiles.apply(profiles.profiles[0].id)
        XCTAssertEqual(route("music")?.device?.uid, "monitor")
        XCTAssertEqual(routes.filter { $0.process.id == "music" }.count, 1, "never on the previous output")
    }
}
