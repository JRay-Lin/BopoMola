import Foundation

package enum EnableCommand {
    package struct Host {
        let bundleURL: URL
        let bundleID: String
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

    static let waitingMessage = "enable: click Allow when macOS asks whether to let “善解輸入法” enable the input method"
    private static let settingsSteps = "enable: System Settings > Keyboard > Input Sources > Edit… > + > Chinese (Traditional), choose 善解輸入法 (BopoMola) or 善解（開發版）, then press Add"

    package static func acceptsArguments(_ arguments: [String]) -> Bool {
        arguments.isEmpty
    }

    package static func host(executablePath: String, home: String) -> Host? {
        guard let executable = realPath(executablePath) else { return nil }
        let bundle = URL(fileURLWithPath: executable)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let parent = bundle.deletingLastPathComponent().path
        let userRoot = realPath(home).map { URL(fileURLWithPath: $0).appendingPathComponent("Library/Input Methods").path }
        guard bundle.pathExtension == "app",
              parent == "/Library/Input Methods" || parent == userRoot,
              let data = try? Data(contentsOf: bundle.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = info["CFBundleIdentifier"] as? String,
              bundleID == "com.nyanako.inputmethod.shanjie" || bundleID == "com.nyanako.inputmethod.shanjie.dev" else {
            return nil
        }
        return Host(bundleURL: bundle, bundleID: bundleID)
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingCString: resolved)
    }

    static func decide(_ state: Registration.State) -> Decision {
        state.accepted && !state.legacyEnabled ? .skipDone : .fullFlow
    }

    package static func run(host: Host, emit: (String) -> Void) -> Report {
        guard let defaults = UserDefaults(suiteName: host.bundleID) else { return report(.invalidHost) }
        let bundleID = host.bundleID
        switch decide(Registration.readState(bundleID: bundleID)) {
        case .skipDone:
            return report(.registration(.init(outcome: .done, skipped: true)))
        case .fullFlow:
            let result = Registration.fullFlow(bundleURL: host.bundleURL, bundleID: bundleID, defaults: defaults) {
                emit(waitingMessage)
                return waitUntilAccepted(isAccepted: { Registration.isAccepted(bundleID: bundleID) })
            }
            return report(.registration(result))
        }
    }

    static func waitUntilAccepted(
        isAccepted: () -> Bool, pause: (TimeInterval) -> Void = Registration.pause,
        uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> Bool {
        let deadline = uptime() + 120
        while true {
            let remaining = deadline - uptime()
            guard remaining > 0 else { return false }
            pause(min(0.5, remaining))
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
