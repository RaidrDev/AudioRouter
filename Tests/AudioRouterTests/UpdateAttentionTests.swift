import AppKit
import XCTest

@MainActor
final class UpdateAttentionTests: XCTestCase {
    private var log: [String] = []
    private var queued: [@MainActor () -> Void] = []

    private lazy var attention = UpdateAttention(
        activate: { [unowned self] in log.append("activate") },
        raiseWindows: { [unowned self] in log.append("raise") },
        later: { [unowned self] in queued.append($0) })

    private func runQueued() {
        let actions = queued
        queued = []
        actions.forEach { $0() }
    }

    func testManualCheckActivatesBeforeSparkleAndRaisesItsWindowAfter() {
        attention.present { log.append("sparkle") }
        XCTAssertEqual(log, ["activate", "sparkle"])
        runQueued()
        XCTAssertEqual(log, ["activate", "sparkle", "activate", "raise"])
    }

    func testAskingAgainWithTheWindowOpenRaisesItAgain() {
        attention.present {}
        runQueued()
        log = []
        attention.present { log.append("sparkle") }
        runQueued()
        XCTAssertEqual(log, ["activate", "sparkle", "activate", "raise"])
    }

    func testScheduledUpdateOnlyLeavesAReminderUntilTheSessionEnds() {
        XCTAssertNil(attention.pendingVersion)
        attention.updateFound(version: "0.4.1", userInitiated: false, sparkleShowsIt: false)
        runQueued()
        XCTAssertEqual(attention.pendingVersion, "0.4.1")
        XCTAssertEqual(log, [], "A scheduled update must not take the focus")

        attention.present { log.append("sparkle") }
        runQueued()
        XCTAssertEqual(log, ["activate", "sparkle", "activate", "raise"])
        XCTAssertEqual(attention.pendingVersion, "0.4.1", "Looking at it doesn't decide anything")

        attention.sessionFinished()
        XCTAssertNil(attention.pendingVersion)
    }

    func testScheduledUpdateThatSparkleShowsComesForwardAndKeepsTheReminder() {
        attention.updateFound(version: "0.4.1", userInitiated: false, sparkleShowsIt: true)
        runQueued()
        XCTAssertEqual(log, ["activate", "raise"])
        XCTAssertEqual(attention.pendingVersion, "0.4.1")
    }

    func testUpdateFoundByAManualCheckComesForwardWithoutAReminder() {
        attention.updateFound(version: "0.4.1", userInitiated: true, sparkleShowsIt: true)
        runQueued()
        XCTAssertEqual(log, ["activate", "raise"])
        XCTAssertNil(attention.pendingVersion)
    }

    func testOnlyVisibleWindowsOfThatBundleAndTheModalAlertAreRaised() {
        let owned = FakeWindow(owner: Owner()), closed = FakeWindow(owner: Owner(), isVisible: false)
        let other = FakeWindow(), alert = FakeWindow()
        let all = [owned, closed, other, alert]

        let raised = UpdateAttention.windows(in: all, from: Bundle(for: Owner.self), modal: alert)
        XCTAssertEqual(raised.map(ObjectIdentifier.init), [owned, alert].map(ObjectIdentifier.init))
        XCTAssertTrue(UpdateAttention.windows(in: all, from: Bundle(for: NSWindow.self), modal: nil).isEmpty)
    }

    func testReminderTextsInEnglishAndSpanish() throws {
        let catalogURL = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Sources/AudioRouter/Localizable.xcstrings").standardized
        let catalog = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any])
        let strings = try XCTUnwrap(catalog["strings"] as? [String: [String: Any]])
        let spanishPath = try XCTUnwrap(Bundle(for: Self.self).path(forResource: "es", ofType: "lproj"))
        let spanishBundle = try XCTUnwrap(Bundle(path: spanishPath))

        // English is the source language, so each key is the English text as long as nothing overrides it.
        XCTAssertEqual(catalog["sourceLanguage"] as? String, "en")
        for (key, spanish) in [("Update Available", "Actualización disponible"),
                               ("Version %@", "Versión %@"),
                               ("AudioRouter, update available", "AudioRouter, actualización disponible")] {
            let localizations = try XCTUnwrap(strings[key]?["localizations"] as? [String: Any], key)
            XCTAssertNil(localizations["en"], key)
            XCTAssertEqual(spanishBundle.localizedString(forKey: key, value: "missing", table: nil), spanish)
        }
    }
}

private final class Owner {}

private final class FakeWindow: UpdateWindow {
    let owner: AnyObject?
    let isVisible: Bool

    init(owner: AnyObject? = nil, isVisible: Bool = true) {
        self.owner = owner
        self.isVisible = isVisible
    }
}
