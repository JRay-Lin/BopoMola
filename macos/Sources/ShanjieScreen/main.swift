import AppKit
import ApplicationServices
import os
import ShanjieSettingsKit

// SPIKE screen context (throwaway): 善解讀畫面.app, outside the sandbox because the accessibility API answers nothing inside it. launchd
// starts it when the input method connects. The text goes back over that connection only: never stored, sent on or logged.
let log = Logger(subsystem: "com.nyanako.inputmethod.shanjie", category: "screen")

final class Service: NSObject, NSXPCListenerDelegate, ScreenReading, Sendable {
    let reader = Reader()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection c: NSXPCConnection) -> Bool {
        c.exportedInterface = NSXPCInterface(with: ScreenReading.self)
        c.exportedObject = self
        c.resume()
        return true
    }

    func read(pid: Int32, caret: CGRect, reply: @escaping @Sendable (Data, Int) -> Void) {
        Task {
            let r = await reader.read(pid: pid, caret: caret)
            log.notice("SCREEN chars=\(r.text?.count ?? 0) ms=\(r.ms)")
            reply(r.text.flatMap { try? JSONEncoder().encode($0) } ?? Data(), r.ms)
        }
    }

    func field(pid: Int32, reply: @escaping @Sendable (Int) -> Void) {
        Task { reply(await reader.field(pid: pid).rawValue) }
    }

    /// A running process keeps the screen permission it started with, so a fresh one is asked. Once it is granted this one ends;
    /// launchd starts it again for the next read.
    func permissions(reply: @escaping @Sendable (Bool, Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var screen = CGPreflightScreenCaptureAccess()
            let stale = !screen && Self.freshScreenPermission()
            if stale { screen = true }
            reply(AXIsProcessTrusted(), screen)
            if stale { DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) } }
        }
    }

    private static func freshScreenPermission() -> Bool {
        let p = Process()
        p.executableURL = Bundle.main.executableURL
        p.arguments = ["--check"]
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 10
    }

    func perform(_ action: String) {
        guard let action = ScreenAction(rawValue: action) else { return }
        DispatchQueue.main.async {
            switch action {
            case .accessibility: _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            case .screen: _ = CGRequestScreenCaptureAccess()
            case .reveal: NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
            }
            let pane = [ScreenAction.accessibility: "Privacy_Accessibility", .screen: "Privacy_ScreenCapture"][action]
            if let pane, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane) { NSWorkspace.shared.open(url) }
        }
    }
}

if CommandLine.arguments.contains("--check") { exit(CGPreflightScreenCaptureAccess() ? 10 : 11) }
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
if CommandLine.arguments.contains("--service") {
    guard let info = Bundle.main.infoDictionary, let name = info[ScreenWire.serviceKey] as? String, let peer = info[ScreenWire.requirementKey] as? String else { exit(1) }
    let service = Service(), listener = NSXPCListener(machServiceName: name)
    listener.setConnectionCodeSigningRequirement(peer)
    listener.delegate = service
    listener.resume()
    log.notice("SCREEN start ax=\(AXIsProcessTrusted()) screen=\(CGPreflightScreenCaptureAccess())")
    Task { let t = await service.reader.prepare(); log.notice("SCREEN warm ms=\(t)") }
    withExtendedLifetime((service, listener)) { app.run() }
}
