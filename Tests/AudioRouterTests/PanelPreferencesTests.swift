import SwiftUI
import XCTest

@MainActor
final class PanelPreferencesTests: XCTestCase {
    func testPercent() {
        for input in ["75", "75%", "  75 % ", "\n75%\t"] {
            XCTAssertEqual(VolumePercent.parse(input, maximum: 100), 0.75)
        }
        for input in ["", " ", "%", "7 5", "75%%", "%10", "1.5", "nan", "45dB"] {
            XCTAssertNil(VolumePercent.parse(input, maximum: 200))
        }
        XCTAssertEqual(VolumePercent.parse("-10%", maximum: 100), 0)
        XCTAssertEqual(VolumePercent.parse("150", maximum: 100), 1)
        XCTAssertEqual(VolumePercent.parse("150%", maximum: 200), 1.5)
        XCTAssertEqual(VolumePercent.parse("201", maximum: 200), 2)
        XCTAssertEqual(VolumePercent.parse("-1", maximum: 200), 0)
    }

    func testVolumeEditRejectsUnchangedAndStaleDrafts() {
        let edit = VolumeEdit(original: 0.504)
        XCTAssertEqual(edit.initialText, "50")
        XCTAssertNil(edit.result("50", current: 0.504, maximum: 100))
        XCTAssertNil(edit.result("75", current: 0.8, maximum: 100))
        XCTAssertNil(edit.result(nil, current: 0.504, maximum: 100))
        XCTAssertEqual(edit.result("75%", current: 0.504, maximum: 100), 0.75)
    }

    func testAppearanceStorage() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = AppStorage(wrappedValue: PanelTheme.system, "panelTheme", store: defaults)
        let icon = AppStorage(wrappedValue: MenuIcon.hifi, "menuIcon", store: defaults)
        let size = AppStorage(wrappedValue: PanelSize.comfortable, "panelSize", store: defaults)
        XCTAssertNil(theme.wrappedValue.appearance)
        XCTAssertEqual(icon.wrappedValue, .hifi)
        XCTAssertEqual(size.wrappedValue.width, 460)
        theme.wrappedValue = .dark
        icon.wrappedValue = .headphones
        size.wrappedValue = .compact
        XCTAssertEqual(defaults.string(forKey: "panelTheme"), "dark")
        XCTAssertEqual(defaults.string(forKey: "menuIcon"), "headphones")
        XCTAssertEqual(defaults.string(forKey: "panelSize"), "compact")
        XCTAssertEqual(PanelTheme.light.appearance?.name, .aqua)
        XCTAssertEqual(PanelTheme.dark.appearance?.name, .darkAqua)
        XCTAssertLessThan(PanelSize.compact.width, PanelSize.comfortable.width)
        for option in MenuIcon.allCases {
            XCTAssertNotNil(NSImage(systemSymbolName: option.rawValue, accessibilityDescription: nil))
        }
    }

    func testWheelAndTrackpad() {
        var scroll = MenuVolumeScroll()
        XCTAssertEqual(scroll.steps(x: 0, y: 3, inverted: false, precise: false, phase: [], momentum: []), 3)
        XCTAssertEqual(scroll.steps(x: 0, y: 1, inverted: true, precise: false, phase: [], momentum: []), -1)
        XCTAssertEqual(scroll.steps(x: 9, y: 1, inverted: false, precise: false, phase: [], momentum: []), 0)
        XCTAssertEqual(scroll.steps(x: 0, y: 12, inverted: true, precise: true, phase: .began, momentum: []), 0)
        XCTAssertEqual(scroll.steps(x: 0, y: 9, inverted: true, precise: true, phase: .changed, momentum: []), -1)
        XCTAssertEqual(scroll.steps(x: 0, y: 30, inverted: false, precise: true, phase: [], momentum: .changed), 0)
    }

    func testScrollKeepsWholeStepsAndFractionButCapsFastEvents() {
        var scroll = MenuVolumeScroll()
        func steps(_ delta: CGFloat) -> Int {
            scroll.steps(x: 0, y: delta, inverted: false, precise: true, phase: .changed, momentum: [])
        }
        XCTAssertEqual(steps(55), 2)
        XCTAssertEqual(steps(5), 1)
        XCTAssertEqual(steps(-65), -3)
        XCTAssertEqual(steps(-500), -4)
        XCTAssertEqual(steps(-1), 0)
        XCTAssertEqual(scroll.steps(x: 0, y: 12, inverted: true, precise: false, phase: [], momentum: []), -4)
    }

    func testMutedOutputRejectsWheelAndDirectVolumeChanges() {
        let source = FakeDeviceSource()
        source.list = [.speakers]
        source.defaultUID = "speakers"
        source.volumes["speakers"] = 0.4
        let audio = SystemAudioController(source: source, alert: FakeAlertVolume(), store: AppPreferenceStore(defaults: MemoryDefaults()))
        audio.start()
        source.mutes["speakers"] = true
        audio.adjustDefaultVolume(steps: 4)
        audio.setVolume(1, for: .speakers)
        XCTAssertEqual(source.volumes["speakers"], 0.4)
        XCTAssertNil(audio.deviceVolumes["speakers"])
        source.mutes["speakers"] = false
        audio.adjustDefaultVolume(steps: 2)
        XCTAssertEqual(source.volumes["speakers"], 0.5)
    }

    func testClosedPanelUsesLiveDefaultVolume() {
        let source = FakeDeviceSource()
        source.list = [.speakers, .headphones]
        source.defaultUID = "speakers"
        let audio = SystemAudioController(source: source, alert: FakeAlertVolume(), store: AppPreferenceStore(defaults: MemoryDefaults()))
        audio.start()
        source.volumes["speakers"] = 0.98
        audio.adjustDefaultVolume(steps: 1)
        XCTAssertEqual(source.volumes["speakers"], 1)
        source.volumes["speakers"] = 0.02
        audio.adjustDefaultVolume(steps: -1)
        XCTAssertEqual(source.volumes["speakers"], 0)
        source.defaultUID = "headphones"
        audio.adjustDefaultVolume(steps: 1)
        XCTAssertNil(source.volumes["headphones"])
        source.volumes["headphones"] = 0.5
        audio.adjustDefaultVolume(steps: 1)
        XCTAssertEqual(source.volumes["headphones"], 0.55)
    }
}
