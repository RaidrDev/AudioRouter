import AppKit
import Carbon
import XCTest

final class QuitPolicyTests: XCTestCase {
    private func quitEvent(reason: OSType? = nil) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass),
                                           eventID: AEEventID(kAEQuitApplication),
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        if let reason {
            event.setParam(NSAppleEventDescriptor(enumCode: reason), forKeyword: AEKeyword(kAEQuitReason))
        }
        return event
    }

    func testShutdownRestartAndLogoutNeverWaitForMuteOrPrompt() {
        for reason in [kAEShutDown, kAERestart, kAEReallyLogOut, kAELogOut] {
            let event = quitEvent(reason: OSType(reason))
            XCTAssertEqual(QuitPolicy.reply(to: event, relaunching: false, hasMuteChanges: true), .terminateNow)

            let attributeEvent = quitEvent()
            attributeEvent.setAttribute(NSAppleEventDescriptor(enumCode: OSType(reason)), forKeyword: AEKeyword(kAEQuitReason))
            XCTAssertEqual(QuitPolicy.reply(to: attributeEvent, relaunching: false, hasMuteChanges: true), .terminateNow)
        }
    }

    func testUpdaterRelaunchSkipsPromptEvenWithoutAnAppleEvent() {
        XCTAssertEqual(QuitPolicy.reply(to: nil, relaunching: true, hasMuteChanges: true), .terminateNow)
        XCTAssertEqual(QuitPolicy.reply(to: quitEvent(), relaunching: true, hasMuteChanges: true), .terminateNow)
    }

    func testOrdinaryQuitStillWaitsForOutstandingMutesOnly() {
        XCTAssertEqual(QuitPolicy.reply(to: nil, relaunching: false, hasMuteChanges: true), .terminateLater)
        XCTAssertEqual(QuitPolicy.reply(to: quitEvent(), relaunching: false, hasMuteChanges: true), .terminateLater)
        XCTAssertEqual(QuitPolicy.reply(to: nil, relaunching: false, hasMuteChanges: false), .terminateNow)
    }
}
