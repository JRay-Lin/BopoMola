import Foundation
import Security
import XCTest
@testable import ShanjieInstall

final class EnableCommandTests: XCTestCase {
    private let settings = "enable: System Settings > Keyboard > Input Sources > Edit… > + > Chinese (Traditional), choose 善解輸入法 (BopoMola) or 善解（開發版）, then press Add"

    func testSkipsOnlyWhenAcceptedWithoutLegacyModes() {
        for listed in [false, true] {
            for accepted in [false, true] {
                for legacy in [false, true] {
                    let state = Registration.State(modeListed: listed, accepted: accepted, legacyEnabled: legacy)
                    XCTAssertEqual(EnableCommand.decide(state), accepted && !legacy ? .skipDone : .fullFlow)
                }
            }
        }
    }

    func testAcceptsOnlyAnEmptyArgumentList() {
        XCTAssertTrue(EnableCommand.acceptsArguments([]))
        for arguments in [["foo"], [""], ["--help"], ["foo", ""]] {
            XCTAssertFalse(EnableCommand.acceptsArguments(arguments))
        }
    }

    func testHostUsesTheRealExecutablePathAndInstalledBundleID() throws {
        let fs = FileManager.default
        let root = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: root) }
        let home = root.appendingPathComponent("home")
        let homeLink = root.appendingPathComponent("alias")
        let installed = home.appendingPathComponent("Library/Input Methods")
        let build = root.appendingPathComponent("build")
        try fs.createDirectory(at: installed, withIntermediateDirectories: true)
        try fs.createSymbolicLink(at: homeLink, withDestinationURL: home)

        let shipping = "com.nyanako.inputmethod.shanjie"
        let dev = "com.nyanako.inputmethod.shanjie.dev"
        let valid = try fixture(in: installed, name: "善解輸入法.app", id: shipping)
        let validDev = try fixture(in: installed, name: "善解（開發版）.app", id: dev)
        let uninstalled = try fixture(in: build, name: "善解輸入法.app", id: shipping)
        let wrongName = try fixture(in: installed, name: "改名.app", id: shipping)
        let nested = try fixture(in: installed.appendingPathComponent("extra"), name: "善解輸入法.app", id: shipping)
        let helpers = valid.deletingLastPathComponent()
        let renamed = helpers.appendingPathComponent("其他指令")
        let misplaced = helpers.deletingLastPathComponent().appendingPathComponent("MacOS/善解輸入法")
        try fs.createDirectory(at: misplaced.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: renamed)
        try Data().write(to: misplaced)
        let wrongExtension = try fixture(in: installed, name: "善解.bundle", id: dev)
        let helperLink = root.appendingPathComponent("helper")
        try fs.createSymbolicLink(at: helperLink, withDestinationURL: valid)

        func localHost(_ path: URL) -> EnableCommand.Host? {
            EnableCommand.host(executablePath: path.path, home: homeLink.path, selfIsDeveloperID: false) { _ in
                XCTFail("Local builds do not require a Developer ID host")
                return false
            }
        }
        XCTAssertEqual(localHost(helperLink)?.bundleID, shipping)
        XCTAssertEqual(localHost(validDev)?.bundleID, dev)
        for path in [uninstalled, wrongName, nested, renamed, misplaced, wrongExtension, root.appendingPathComponent("missing")] {
            XCTAssertNil(localHost(path), path.path)
        }
        for (name, id) in [("善解輸入法.app", dev), ("善解（開發版）.app", shipping), ("善解輸入法.app", "org.example.ime")] {
            let mismatched = try fixture(in: installed, name: name, id: id)
            XCTAssertNil(localHost(mismatched), id)
        }
        let shippingBundle = installed.appendingPathComponent("善解輸入法.app")
        try fs.removeItem(at: shippingBundle)
        let noPlist = try fixture(in: installed, name: "善解輸入法.app", id: nil)
        XCTAssertNil(localHost(noPlist))
        try fs.removeItem(at: shippingBundle)
        try fs.createSymbolicLink(at: shippingBundle, withDestinationURL: build.appendingPathComponent("善解輸入法.app"))
        XCTAssertNil(localHost(valid))
    }

    func testDeveloperIDHelperRequiresSignedShippingHost() throws {
        let fs = FileManager.default
        let home = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fs.removeItem(at: home) }
        let installed = home.appendingPathComponent("Library/Input Methods")
        let shipping = "com.nyanako.inputmethod.shanjie"
        let helper = try fixture(in: installed, name: "善解輸入法.app", id: shipping)
        let devHelper = try fixture(in: installed, name: "善解（開發版）.app", id: shipping + ".dev")
        XCTAssertNil(EnableCommand.host(executablePath: devHelper.path, home: home.path, selfIsDeveloperID: true) { _ in true })
        for valid in [false, true] {
            var checked: [String] = []
            let host = EnableCommand.host(executablePath: helper.path, home: home.path, selfIsDeveloperID: true) { url in
                checked.append(url.resolvingSymlinksInPath().path)
                return valid
            }
            XCTAssertEqual(checked, [installed.appendingPathComponent("善解輸入法.app").resolvingSymlinksInPath().path])
            XCTAssertEqual(host?.bundleID, valid ? shipping : nil)
        }
    }

    func testHelperSignature() {
        let cases: [(OSStatus, OSStatus, OSStatus?, Bool?)] = [
            (errSecSuccess, errSecSuccess, errSecSuccess, true),
            (errSecSuccess, errSecCSReqFailed, nil, false),
            (errSecSuccess, errSecCSUnsigned, errSecSuccess, nil),
            (errSecSuccess, errSecSuccess, errSecCSReqFailed, nil),
            (errSecSuccess, errSecSuccess, nil, nil),
            (errSecCSUnsigned, errSecCSReqFailed, errSecSuccess, nil),
            (errSecCSReqFailed, errSecSuccess, errSecSuccess, nil),
            (errSecParam, errSecSuccess, errSecSuccess, nil),
            (errSecSuccess, errSecParam, errSecSuccess, nil),
            (errSecSuccess, errSecSuccess, errSecParam, nil),
        ]
        for (validity, team, identifier, expected) in cases {
            XCTAssertEqual(EnableCommand.isDeveloperID(validity: validity, team: team, identifier: identifier),
                           expected, "\(validity), \(team), \(String(describing: identifier))")
        }
    }

    func testReleaseBuildNeverTrustsAsLocal() {
        XCTAssertNil(EnableCommand.isDeveloperID(validity: errSecSuccess, team: errSecCSReqFailed, identifier: nil,
                                                 releaseBuild: true))
        XCTAssertEqual(EnableCommand.isDeveloperID(validity: errSecSuccess, team: errSecSuccess,
                                                   identifier: errSecSuccess, releaseBuild: true), true)
        XCTAssertEqual(EnableCommand.isDeveloperID(validity: errSecSuccess, team: errSecCSReqFailed, identifier: nil,
                                                   releaseBuild: false), false)
    }

    func testUnlistedUpgrade() {
        var elapsed: TimeInterval = 0
        let report = EnableCommand.run(
            readState: { .init(modeListed: false, accepted: elapsed >= 2, legacyEnabled: false) },
            listedOrEnabled: { true },
            pause: { elapsed += $0 },
            fullFlow: { _ in XCTFail("Upgrade recovered"); return .init(outcome: .done) })
        XCTAssertEqual(elapsed, 2)
        XCTAssertEqual(report, .init(exitCode: 0, messages: ["enable: already enabled"]))
    }

    func testFreshInstall() {
        let report = EnableCommand.run(
            readState: { .init(modeListed: false, accepted: false, legacyEnabled: false) },
            listedOrEnabled: { false },
            pause: { _ in XCTFail("First install should not wait") },
            fullFlow: { _ in .init(outcome: .done) })
        XCTAssertEqual(report, .init(exitCode: 0, messages: ["enable: registered and enabled"]))
    }

    func testUpgradeRecoverySkipsFullFlowEvenOnLastRecheck() {
        for acceptedAt: TimeInterval in [0, 0.25, 2] {
            var elapsed: TimeInterval = 0
            let report = EnableCommand.run(
                readState: { .init(modeListed: true, accepted: elapsed >= acceptedAt, legacyEnabled: false) },
                pause: { XCTAssertEqual($0, 0.25); elapsed += $0 },
                fullFlow: { _ in XCTFail("Already enabled"); return .init(outcome: .done) })
            XCTAssertEqual(elapsed, acceptedAt)
            XCTAssertEqual(report, .init(exitCode: 0, messages: ["enable: already enabled"]))
        }
    }

    func testFullFlowRunsOnceAfterRecheckingOnlyListedModes() {
        for listed in [false, true] {
            var elapsed: TimeInterval = 0
            var flows = 0
            let report = EnableCommand.run(
                readState: { .init(modeListed: listed, accepted: false, legacyEnabled: false) },
                pause: { elapsed += $0 },
                fullFlow: { _ in
                    XCTAssertEqual(elapsed, listed ? 2 : 0)
                    flows += 1
                    return .init(outcome: .notAccepted)
                })
            XCTAssertEqual(flows, 1)
            XCTAssertEqual(report.exitCode, 3)
            XCTAssertEqual(report.messages.last, settings)
        }
    }

    func testListedModeCanDisappearBrieflyDuringUpgrade() {
        var elapsed: TimeInterval = 0
        let report = EnableCommand.run(
            readState: { .init(modeListed: elapsed != 0.25, accepted: elapsed >= 0.5, legacyEnabled: false) },
            pause: { elapsed += $0 },
            fullFlow: { _ in XCTFail("Upgrade recovered"); return .init(outcome: .done) })
        XCTAssertEqual(elapsed, 0.5)
        XCTAssertEqual(report, .init(exitCode: 0, messages: ["enable: already enabled"]))
    }

    func testHostSwappedDuringRecheckIsNeverRegistered() {
        var disabled = 0
        let report = EnableCommand.run(
            readState: { .init(modeListed: true, accepted: false, legacyEnabled: false) },
            pause: { _ in },
            hostStillTrusted: { false },
            disable: { disabled += 1 },
            fullFlow: { _ in XCTFail("Registered a host that no longer passes the check"); return .init(outcome: .done) })
        XCTAssertEqual(report, EnableCommand.report(.invalidHost))
        XCTAssertEqual(disabled, 0)
    }

    func testHostSwappedAfterEnablingIsDisabledAgain() {
        for outcome in [Registration.Outcome.done, .notAccepted, .enableFailed, .modeNotListed] {
            var checks = 0
            var disabled = 0
            let report = EnableCommand.run(
                readState: { .init(modeListed: false, accepted: false, legacyEnabled: false) },
                pause: { _ in },
                hostStillTrusted: { checks += 1; return checks == 1 },
                disable: { disabled += 1 },
                fullFlow: { _ in .init(outcome: outcome) })
            XCTAssertEqual(checks, 2)
            XCTAssertEqual(disabled, 1)
            XCTAssertEqual(report, EnableCommand.report(.invalidHost))
        }
    }

    func testUnchangedHostIsCheckedBeforeAndAfterRegistering() {
        var checks = 0
        var disabled = 0
        let report = EnableCommand.run(
            readState: { .init(modeListed: false, accepted: false, legacyEnabled: false) },
            pause: { _ in },
            hostStillTrusted: { checks += 1; return true },
            disable: { disabled += 1 },
            fullFlow: { _ in .init(outcome: .done) })
        XCTAssertEqual(checks, 2)
        XCTAssertEqual(disabled, 0)
        XCTAssertEqual(report, .init(exitCode: 0, messages: ["enable: registered and enabled"]))
    }

    func testWaitTrust() {
        let cases: [(failure: TimeInterval?, checks: [TimeInterval], polls: [TimeInterval])] = [
            (0, [0], []),
            (0.5, [0, 0.5], []),
            (1, [0, 0.5, 1], [0.5]),
            (1.5, [0, 0.5, 1, 1.5], [0.5, 1]),
            (nil, [0, 0.5, 1, 1.5], [0.5, 1, 1.5]),
        ]
        for (failureTime, expectedChecks, expectedPolls) in cases {
            var now: TimeInterval = 0
            var checks: [TimeInterval] = []
            var polls: [TimeInterval] = []
            var messages: [String] = []
            var disabled = 0
            var registering = false
            let report = EnableCommand.run(
                readState: { .init(modeListed: false, accepted: false, legacyEnabled: false) },
                hostStillTrusted: {
                    guard registering else { return true }
                    checks.append(now)
                    return now != failureTime
                },
                disable: { disabled += 1 },
                fullFlow: { hostStillTrusted in
                    registering = true
                    defer { registering = false }
                    let accepted = EnableCommand.waitForAcceptance(
                        selfIsDeveloperID: true, macOSMajorVersion: 27, hasGraphicAccess: true,
                        hostStillTrusted: hostStillTrusted, emit: { messages.append($0) },
                        isAccepted: { polls.append(now); return now >= 1.5 },
                        pause: { now += $0 }, uptime: { now })
                    return .init(outcome: accepted ? .done : .notAccepted)
                })
            XCTAssertEqual(now, failureTime ?? 1.5)
            XCTAssertEqual(checks, expectedChecks)
            XCTAssertEqual(polls, expectedPolls)
            XCTAssertEqual(messages, failureTime == 0 ? [] : [EnableCommand.waitingMessage])
            XCTAssertEqual(disabled, failureTime == nil ? 0 : 1)
            XCTAssertEqual(report, failureTime == nil ? EnableCommand.report(.registration(.init(outcome: .done)))
                                                      : EnableCommand.report(.invalidHost))
        }
    }

    func testOnlyDeveloperIDWithGraphicAccessOnMacOS27OrLaterPromptsAndWaits() {
        for signed in [false, true] {
            for major in [26, 27, 28] {
                for graphics in [false, true] {
                    var messages: [String] = []
                    var waits = 0
                    let accepted = EnableCommand.waitForAcceptance(
                        selfIsDeveloperID: signed, macOSMajorVersion: major, hasGraphicAccess: graphics,
                        hostStillTrusted: { true }, emit: { messages.append($0) },
                        isAccepted: { true }, pause: { _ in waits += 1 })
                    let expected = signed && major >= 27 && graphics
                    XCTAssertEqual(accepted, expected)
                    XCTAssertEqual(messages, expected ? [EnableCommand.waitingMessage] : [])
                    XCTAssertEqual(waits, expected ? 1 : 0)
                }
            }
        }
    }

    func testReportsUsageAndInvalidHost() {
        XCTAssertEqual(EnableCommand.report(.usage), .init(exitCode: 2, messages: ["usage: 善解輸入法"]))
        XCTAssertEqual(EnableCommand.report(.invalidHost),
                       .init(exitCode: 1, messages: ["enable: expected 善解輸入法 or 善解（開發版） installed in Library/Input Methods"]))
    }

    func testReportsRegistrationOutcomes() {
        let cases: [(Registration.Result, Int32, [String])] = [
            (.init(outcome: .done, skipped: true), 0, ["enable: already enabled"]),
            (.init(outcome: .done), 0, ["enable: registered and enabled"]),
            (.init(outcome: .done, registerFailed: true, legacyDisableFailed: true), 0,
             ["enable: warning: TISRegisterInputSource failed", "enable: warning: TISDisableInputSource failed",
              "enable: registered and enabled"]),
            (.init(outcome: .registrationFailed, registerFailed: true), 1, ["enable: TISRegisterInputSource failed"]),
            (.init(outcome: .enableFailed), 1, ["enable: TISEnableInputSource failed"]),
            (.init(outcome: .modeNotListed), 3, ["enable: the input mode is not listed yet", settings]),
            (.init(outcome: .notAccepted), 3, ["enable: the system has not accepted the input method yet", settings]),
        ]
        for (result, exitCode, messages) in cases {
            XCTAssertEqual(EnableCommand.report(.registration(result)), .init(exitCode: exitCode, messages: messages))
        }
        XCTAssertEqual(EnableCommand.waitingMessage, "enable: click Allow when macOS asks whether to let “善解輸入法” enable the input method. Press Ctrl-C at any time to skip waiting and add it in System Settings.")
    }

    func testWaitPollsEveryHalfSecondUntilAccepted() {
        var now: TimeInterval = 0
        var checks: [TimeInterval] = []
        XCTAssertTrue(EnableCommand.waitUntilAccepted(
            hostStillTrusted: { true },
            isAccepted: { checks.append(now); return now >= 1.5 },
            pause: { now += $0 }, uptime: { now }
        ))
        XCTAssertEqual(checks, [0.5, 1, 1.5])
    }

    func testWaitStopsAtTwoMinutes() {
        var now: TimeInterval = 0
        var checks = 0
        XCTAssertFalse(EnableCommand.waitUntilAccepted(
            hostStillTrusted: { true },
            isAccepted: { checks += 1; return false },
            pause: { now += $0 }, uptime: { now }
        ))
        XCTAssertEqual(now, 120)
        XCTAssertEqual(checks, 240)
    }

    private func fixture(in folder: URL, name: String, id: String?) throws -> URL {
        let contents = folder.appendingPathComponent(name).appendingPathComponent("Contents")
        let helpers = contents.appendingPathComponent("Helpers")
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        if let id {
            let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": id], format: .xml, options: 0)
            try plist.write(to: contents.appendingPathComponent("Info.plist"))
        }
        let helper = helpers.appendingPathComponent("善解輸入法")
        try Data().write(to: helper)
        return helper
    }
}
