import Foundation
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
        let wrongID = try fixture(in: installed, name: "其他.app", id: "org.example.ime")
        let noPlist = try fixture(in: installed, name: "無清單.app", id: nil)
        let wrongExtension = try fixture(in: installed, name: "善解.bundle", id: dev)
        let helperLink = root.appendingPathComponent("helper")
        let installedLink = installed.appendingPathComponent("指向組建.app")
        try fs.createSymbolicLink(at: helperLink, withDestinationURL: valid)
        try fs.createSymbolicLink(at: installedLink,
                                  withDestinationURL: uninstalled.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent())

        XCTAssertEqual(EnableCommand.host(executablePath: helperLink.path, home: homeLink.path)?.bundleID, shipping)
        XCTAssertEqual(EnableCommand.host(executablePath: validDev.path, home: homeLink.path)?.bundleID, dev)
        let linkedBuild = installedLink.appendingPathComponent("Contents/Helpers/善解輸入法")
        for path in [uninstalled, linkedBuild, wrongID, noPlist, wrongExtension, root.appendingPathComponent("missing")] {
            XCTAssertNil(EnableCommand.host(executablePath: path.path, home: home.path), path.path)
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
        XCTAssertEqual(EnableCommand.waitingMessage, "enable: click Allow when macOS asks whether to let “善解輸入法” enable the input method")
    }

    func testWaitPollsEveryHalfSecondUntilAccepted() {
        var now: TimeInterval = 0
        var checks: [TimeInterval] = []
        XCTAssertTrue(EnableCommand.waitUntilAccepted(
            isAccepted: { checks.append(now); return now >= 1.5 },
            pause: { now += $0 }, uptime: { now }
        ))
        XCTAssertEqual(checks, [0.5, 1, 1.5])
    }

    func testWaitStopsAtTwoMinutes() {
        var now: TimeInterval = 0
        var checks = 0
        XCTAssertFalse(EnableCommand.waitUntilAccepted(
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
