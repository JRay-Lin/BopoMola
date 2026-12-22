import ShanjieInstall
import XCTest

// docs/spec/install-and-update.md §10.1, acceptance 1.
final class InstallerFlowTests: XCTestCase {
    func testEveryOutcomeHasItsScreen() {
        XCTAssertEqual(InstallerFlow.next(after: .done), .tryIt)
        XCTAssertEqual(InstallerFlow.next(after: .modeNotListed), .activate)
        XCTAssertEqual(InstallerFlow.next(after: .notAccepted), .waiting)
        XCTAssertEqual(InstallerFlow.next(after: .registrationFailed), .failed)
        XCTAssertEqual(InstallerFlow.next(after: .enableFailed), .failed)
    }

    /// docs/spec/install-and-update.md §5.7, §5.9, the table of screens after a location change, every cell.
    func testMovedScreens() {
        let all: [Registration.Outcome] = [.done, .modeNotListed, .notAccepted, .registrationFailed, .enableFailed]
        // A move (P1: listed again after the log out) is never told to add it; a first install is, unless the system
        // already accepted it.
        let move: [Registration.Outcome: InstallerScreen] = [
            .done: .logOut, .notAccepted: .logOut, .modeNotListed: .logOut,
            .registrationFailed: .failedLogOut, .enableFailed: .failedLogOut,
        ]
        let first: [Registration.Outcome: InstallerScreen] = [
            .done: .logOut, .notAccepted: .logOutThenAdd, .modeNotListed: .logOutThenAdd,
            .registrationFailed: .failedLogOut, .enableFailed: .failedLogOut,
        ]
        for outcome in all {
            XCTAssertEqual(InstallerFlow.next(after: outcome, moved: true, firstInstall: false), move[outcome], "move, \(outcome)")
            XCTAssertEqual(InstallerFlow.next(after: outcome, moved: true, firstInstall: true), first[outcome], "first install, \(outcome)")
            for firstInstall in [false, true] {
                XCTAssertEqual(InstallerFlow.next(after: outcome, moved: false, firstInstall: firstInstall), InstallerFlow.next(after: outcome),
                               "not moved, \(outcome)")
                // Never a poll or a trip to System Settings before the log out.
                XCTAssertNotEqual(InstallerFlow.next(after: outcome, moved: true, firstInstall: firstInstall), .waiting)
                XCTAssertNotEqual(InstallerFlow.next(after: outcome, moved: true, firstInstall: firstInstall), .activate)
            }
        }
    }

    /// docs/spec/install-and-update.md §5.7, §5.9: the System Settings watch only after an enable call, only for the log-out pages.
    func testWatchesSystemSettingsOnlyAfterAnEnableCallOnTheLogOutPages() {
        let screens: [InstallerScreen] = [.tryIt, .activate, .waiting, .failed, .logOut, .logOutThenAdd, .failedLogOut]
        for screen in screens {
            for outcome in [Registration.Outcome.done, .notAccepted, .enableFailed] {
                XCTAssertEqual(InstallerFlow.watchesSystemSettings(after: Registration.Result(outcome: outcome), screen: screen),
                               screen == .logOut || screen == .logOutThenAdd, "\(outcome) \(screen)")
                // A skipped registration made no TIS call, so System Settings was not opened.
                XCTAssertFalse(InstallerFlow.watchesSystemSettings(after: Registration.Result(outcome: outcome, skipped: true), screen: screen))
            }
            // Stopped before the enable call.
            for outcome in [Registration.Outcome.modeNotListed, .registrationFailed] {
                XCTAssertFalse(InstallerFlow.watchesSystemSettings(after: Registration.Result(outcome: outcome), screen: screen), "\(outcome) \(screen)")
            }
        }
    }

    func testPicksTheSelectableZhuyinMode() {
        let id = "com.nyanako.inputmethod.shanjie"
        // The input method itself, a leftover mode of an earlier version, then the one mode.
        let listed: [(modeID: String?, selectable: Bool)] = [(nil, false), ("\(id).standard", true), ("\(id).zhuyin", true)]
        XCTAssertEqual(InstallerFlow.modeIndex(listed, bundleID: id), 2)
    }

    func testNoModeWhenMissingOrNotSelectable() {
        let id = "com.nyanako.inputmethod.shanjie"
        XCTAssertNil(InstallerFlow.modeIndex([(nil, false), ("\(id).eten", true)], bundleID: id))
        XCTAssertNil(InstallerFlow.modeIndex([("\(id).zhuyin", false)], bundleID: id))
        XCTAssertNil(InstallerFlow.modeIndex([("other.zhuyin", true)], bundleID: id))
    }
}
