import Foundation
import Security
import UpdateHost

package enum EnableCommand {
    package struct Host {
        package let bundleURL: URL
        let bundleID: String
        let selfIsDeveloperID: Bool
    }

    enum Decision: Equatable {
        case skipDone, fullFlow
    }

    package enum Outcome {
        case usage, invalidHost, registration(Registration.Result)
    }

    package struct Report: Equatable {
        package let exitCode: Int32
        package let messages: [String]
    }

    static let waitingMessage = "enable: click Allow when macOS asks whether to let “善解輸入法” enable the input method. Press Ctrl-C at any time to skip waiting and add it in System Settings."
    private static let settingsSteps = "enable: System Settings > Keyboard > Input Sources > Edit… > + > Chinese (Traditional), choose 善解輸入法 (BopoMola) or 善解（開發版）, then press Add"

    package static func acceptsArguments(_ arguments: [String]) -> Bool {
        arguments.isEmpty
    }

    package static func isDeveloperID(
        validity: OSStatus, team: OSStatus, identifier: OSStatus?, releaseBuild: Bool = false
    ) -> Bool? {
        guard validity == errSecSuccess else { return nil }
        switch team {
        case errSecSuccess: return identifier == errSecSuccess ? true : nil
        case errSecCSReqFailed: return releaseBuild ? nil : false
        default: return nil
        }
    }

    package static func host(
        executablePath: String, home: String, selfIsDeveloperID: Bool, hostSatisfiesRequirement: (URL) -> Bool
    ) -> Host? {
        guard let executable = realPath(executablePath),
              let bundle = UpdateHost.host(helper: URL(fileURLWithPath: executable), roots: UpdateHost.roots(home: home)),
              executable == bundle.path + "/Contents/Helpers/善解輸入法",
              let data = try? Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = info["CFBundleIdentifier"] as? String else { return nil }
        return trustedHost(bundle: bundle, bundleID: bundleID, selfIsDeveloperID: selfIsDeveloperID,
                           hostSatisfiesRequirement: hostSatisfiesRequirement)
    }

    static func trustedHost(
        bundle: URL, bundleID: String, selfIsDeveloperID: Bool, hostSatisfiesRequirement: (URL) -> Bool
    ) -> Host? {
        switch (bundle.lastPathComponent, bundleID) {
        case ("善解輸入法.app", "com.nyanako.inputmethod.shanjie"):
            guard !selfIsDeveloperID || hostSatisfiesRequirement(bundle) else { return nil }
        case ("善解（開發版）.app", "com.nyanako.inputmethod.shanjie.dev"):
            guard !selfIsDeveloperID else { return nil }
        default: return nil
        }
        return Host(bundleURL: bundle, bundleID: bundleID, selfIsDeveloperID: selfIsDeveloperID)
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingCString: resolved)
    }

    static func decide(_ state: Registration.State) -> Decision {
        state.accepted && !state.legacyEnabled ? .skipDone : .fullFlow
    }

    package static func run(
        host: Host, macOSMajorVersion: Int, hasGraphicAccess: Bool, hostStillTrusted: @escaping () -> Bool,
        emit: (String) -> Void
    ) -> Report {
        guard let defaults = UserDefaults(suiteName: host.bundleID) else { return report(.invalidHost) }
        let bundleID = host.bundleID
        return run(
            readState: { Registration.readState(bundleID: bundleID) },
            listedOrEnabled: { Registration.listedOrEnabled(bundleID: bundleID) },
            hostStillTrusted: hostStillTrusted,
            disable: { Registration.disableAll(bundleID: bundleID) }
        ) { verifyHost in
            Registration.fullFlow(bundleURL: host.bundleURL, bundleID: bundleID, defaults: defaults) {
                waitForAcceptance(selfIsDeveloperID: host.selfIsDeveloperID, macOSMajorVersion: macOSMajorVersion,
                                  hasGraphicAccess: hasGraphicAccess, hostStillTrusted: verifyHost, emit: emit,
                                  isAccepted: { Registration.isAccepted(bundleID: bundleID) })
            }
        }
    }

    static func run(
        readState: () -> Registration.State, listedOrEnabled: () -> Bool = { false },
        pause: (TimeInterval) -> Void = Registration.pause,
        hostStillTrusted: @escaping () -> Bool = { true }, disable: () -> Void = {},
        fullFlow: (_ verifyHost: () -> Bool) -> Registration.Result
    ) -> Report {
        let initial = readState()
        var decision = decide(initial)
        let recheck = initial.modeListed || listedOrEnabled()
        var waited: TimeInterval = 0
        while recheck, decision == .fullFlow, waited < Registration.listedRecheckLimit {
            pause(Registration.listedRecheckInterval)
            waited += Registration.listedRecheckInterval
            decision = decide(readState())
        }
        if decision == .skipDone {
            return report(.registration(.init(outcome: .done, skipped: true)))
        }
        guard hostStillTrusted() else { return report(.invalidHost) }
        var trusted = true
        let result = fullFlow {
            trusted = trusted && hostStillTrusted()
            return trusted
        }
        guard trusted && hostStillTrusted() else {
            disable()
            return report(.invalidHost)
        }
        return report(.registration(result))
    }

    static func waitForAcceptance(
        selfIsDeveloperID: Bool, macOSMajorVersion: Int, hasGraphicAccess: Bool,
        hostStillTrusted: () -> Bool, emit: (String) -> Void, isAccepted: () -> Bool,
        pause: (TimeInterval) -> Void = Registration.pause,
        uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> Bool {
        guard selfIsDeveloperID, macOSMajorVersion >= 27, hasGraphicAccess, hostStillTrusted() else { return false }
        emit(waitingMessage)
        return waitUntilAccepted(hostStillTrusted: hostStillTrusted, isAccepted: isAccepted, pause: pause, uptime: uptime)
    }

    static func waitUntilAccepted(
        hostStillTrusted: () -> Bool, isAccepted: () -> Bool, pause: (TimeInterval) -> Void = Registration.pause,
        uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> Bool {
        let deadline = uptime() + 120
        while true {
            let remaining = deadline - uptime()
            guard remaining > 0 else { return false }
            pause(min(0.5, remaining))
            guard hostStillTrusted() else { return false }
            if isAccepted() { return true }
        }
    }

    package static func report(_ outcome: Outcome) -> Report {
        switch outcome {
        case .usage:
            return Report(exitCode: 2, messages: ["usage: 善解輸入法"])
        case .invalidHost:
            return Report(exitCode: 1, messages: ["enable: expected 善解輸入法 or 善解（開發版） installed in Library/Input Methods"])
        case .registration(let result):
            var messages: [String] = []
            if result.registerFailed, result.outcome != .registrationFailed {
                messages.append("enable: warning: TISRegisterInputSource failed")
            }
            if result.legacyDisableFailed { messages.append("enable: warning: TISDisableInputSource failed") }
            switch result.outcome {
            case .done:
                let message = result.skipped ? "enable: already enabled" : "enable: registered and enabled"
                return Report(exitCode: 0, messages: messages + [message])
            case .registrationFailed:
                return Report(exitCode: 1, messages: ["enable: TISRegisterInputSource failed"])
            case .enableFailed:
                return Report(exitCode: 1, messages: messages + ["enable: TISEnableInputSource failed"])
            case .modeNotListed:
                return Report(exitCode: 3, messages: messages + ["enable: the input mode is not listed yet", settingsSteps])
            case .notAccepted:
                return Report(exitCode: 3, messages: messages + ["enable: the system has not accepted the input method yet", settingsSteps])
            }
        }
    }
}
