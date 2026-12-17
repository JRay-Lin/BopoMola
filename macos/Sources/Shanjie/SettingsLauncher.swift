import AppKit
import Darwin
import ShanjieKit

/// 善解設定… (docs/spec/macos-shell.md §9.1, SETTINGS-PROC-1): the window runs in `Contents/Helpers/善解設定.app`, started here with
/// `posix_spawn` (only fds 0 and 1 handed over, fd 2 to /dev/null, no environment, every other fd closed), so the input method never
/// loads SwiftUI. One child at a time; a second 善解設定… brings the open window forward. The child's commands reach `SettingsHost`;
/// the 雙拼 import's file panel is opened here, where the user-selected-file permission is. Nothing here blocks the main thread or logs.
@MainActor
final class SettingsLauncher {
    /// After `close()`'s `close` event, SIGTERM when the child has not ended (provisional, SETTINGS-PROC-1 step 0 item 11 not measured).
    static let closeGrace: TimeInterval = 1
    /// Then SIGKILL.
    static let killGrace: TimeInterval = 2
    /// `selectLayout` rebuilds the engine for about a second on the main thread: at most one every this many seconds, newest wins (§1.2).
    static let layoutInterval: TimeInterval = 2
    /// `refreshExternal` reads secure input and the backup flag, `checkNow` goes to the network: repeats closer than this are dropped.
    static let debounce: TimeInterval = 1
    /// SETTINGS-PROC-1 §1.6: on release builds the child must be this program's own Developer ID helper, the same anchor as the updater.
    static let requirementText =
        #"anchor apple generic and identifier "com.nyanako.inputmethod.shanjie.settings" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "2LJ882GPY8""#

    private let host: SettingsHost
    private let buildID: String
    private var pipe: SettingsPipe?
    /// The running child, until reaped; a child left showing the handshake's 請重新開啟輸入法 has no pipe but is still here.
    private var child: pid_t = 0
    private var exitSource: DispatchSourceProcess?
    private var pendingPage: SettingsPage?
    private var importPanel: NSOpenPanel?
    private var lastLayout = Date.distantPast
    private var pendingLayout: InputMode?
    private var last: [String: Date] = [:]

    init(shell: Shell) {
        host = SettingsHost(shell: shell)
        host.models = ModelList.load(from: Bundle.main.url(forResource: "models", withExtension: "tsv"))
        host.location = Bundle.main.bundleURL.deletingLastPathComponent().path == "/Library/Input Methods" ? .system : .user
        let localized = (Bundle.main.localizedInfoDictionary?["CFBundleDisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let plain = (Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        host.displayName = localized ?? plain ?? "善解"
        buildID = (Bundle.main.object(forInfoDictionaryKey: "ShanjieBuildID") as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "dev"
        host.onEvent = { [weak self] e in self?.pipe?.send(e) }
        host.onImportRequest = { [weak self] in self?.openImportPanel() }
    }

    func show(page: SettingsPage? = nil) {
        if let pipe, pipe.isOpen {
            if pipe.handshakeDone { pipe.send(.show(page)) } else if let page { pendingPage = page }
            return
        }
        guard child == 0 else { return }  // a child still ending, or showing the handshake's line
        pendingPage = page
        spawn()
    }

    /// Before 善解更新 or System Settings opens (docs/spec/install-and-update.md §3.6, §3.8): the window closes. Never waits here;
    /// the child that does not end in time gets SIGTERM, then SIGKILL, from timers.
    func close() {
        guard let pipe, pipe.isOpen else { return }
        closeImportPanel()
        pipe.send(.close)
        let pid = child
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.closeGrace) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.child == pid, pid != 0 else { return }
                self.pipe?.close()  // SIGTERM
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.killGrace) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, self.child == pid, pid != 0 else { return }
                        kill(pid, SIGKILL)
                    }
                }
            }
        }
    }

    // MARK: child

    private func spawn() {
        let app = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/善解設定.app")
        guard let exe = Bundle(url: app)?.executableURL?.path else { return }
        #if SHANJIE_RELEASE_BUILD
        guard Self.isOwnHelper(app) else { return }
        #endif
        var toChild: [Int32] = [-1, -1], fromChild: [Int32] = [-1, -1]
        guard Darwin.pipe(&toChild) == 0 else { return }
        guard Darwin.pipe(&fromChild) == 0 else {
            Darwin.close(toChild[0]); Darwin.close(toChild[1])
            return
        }
        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        posix_spawn_file_actions_adddup2(&fa, toChild[0], 0)
        posix_spawn_file_actions_adddup2(&fa, fromChild[1], 1)
        posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))
        var pid: pid_t = 0
        let argv: [UnsafeMutablePointer<CChar>?] = [strdup(exe), nil]
        let envp: [UnsafeMutablePointer<CChar>?] = [nil]
        let rc = posix_spawn(&pid, exe, &fa, &attr, argv, envp)
        posix_spawn_file_actions_destroy(&fa)
        posix_spawnattr_destroy(&attr)
        free(argv[0])
        Darwin.close(toChild[0])
        Darwin.close(fromChild[1])
        guard rc == 0 else {
            Darwin.close(toChild[1]); Darwin.close(fromChild[0])
            return
        }
        child = pid
        let src = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        src.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.reap(pid) } }
        exitSource = src
        src.resume()
        let p = SettingsPipe(pid: pid, toChild: toChild[1], fromChild: fromChild[0])
        p.onHello = { [weak self, weak p] version, build in
            guard let self, version == SettingsWire.protocolVersion, build == self.buildID else {
                // §1.2: the child shows 請重新開啟輸入法 and ends by itself; no command of it is taken.
                p?.terminateOnClose = false
                return false
            }
            return true
        }
        p.onHandshake = { [weak self] in
            guard let self else { return }
            self.host.sendAll()
            self.pipe?.send(.show(self.pendingPage))
            self.pendingPage = nil
        }
        p.onCommands = { [weak self] cs in self?.take(cs) }
        p.onClosed = { [weak self] in self?.disconnected() }
        pipe = p
        p.start()
        p.send(.hello(protocolVersion: SettingsWire.protocolVersion, build: buildID))
        // A child that ended before its process source was armed never fires it.
        reap(pid)
    }

    private func reap(_ pid: pid_t) {
        guard pid == child, pid != 0 else { return }
        var st: Int32 = 0
        guard waitpid(pid, &st, WNOHANG) == pid else { return }
        child = 0
        exitSource?.cancel()
        exitSource = nil
        pipe?.reaped = true
        pipe?.close()
        pipe = nil
    }

    private func disconnected() {
        closeImportPanel()
        host.disconnected()
        lastLayout = .distantPast
        pendingLayout = nil
    }

    #if SHANJIE_RELEASE_BUILD
    private static func isOwnHelper(_ app: URL) -> Bool {
        var code: SecStaticCode?
        var req: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirementText as CFString, [], &req) == errSecSuccess, let req
        else { return false }
        return SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), req) == errSecSuccess
    }
    #endif

    // MARK: commands

    private func take(_ commands: [SettingsCommand]) {
        for c in commands {
            switch c {
            case .set(.layout(let m)): applyLayout(m)
            case .refreshExternal, .checkNow:
                let key = "\(c)"
                let now = Date()
                if let t = last[key], now.timeIntervalSince(t) < Self.debounce { continue }
                last[key] = now
                host.apply(c)
            default: host.apply(c)
            }
        }
    }

    private func applyLayout(_ m: InputMode) {
        let wait = Self.layoutInterval - Date().timeIntervalSince(lastLayout)
        if wait <= 0 {
            lastLayout = Date()
            host.apply(.set(.layout(m)))
            return
        }
        let armed = pendingLayout != nil
        pendingLayout = m
        guard !armed else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let m = self.pendingLayout, self.pipe?.isOpen == true else { return }
                self.pendingLayout = nil
                self.lastLayout = Date()
                self.host.apply(.set(.layout(m)))
            }
        }
    }

    // MARK: 匯入自訂方案…

    /// The input method's own panel (SETTINGS-PROC-1 §1.3): not a sheet (the window is another process's), one level above the window,
    /// non-modal so other apps keep working; while it is up the window's controls are locked through the snapshot's `importBusy`.
    private func openImportPanel() {
        guard importPanel == nil, pipe?.isOpen == true else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.canCreateDirectories = false
        panel.treatsFilePackagesAsDirectories = false
        panel.resolvesAliases = true
        panel.prompt = MenuText.shuangpinImportPrompt
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        importPanel = panel
        host.setImportPanelOpen(true)
        NSApp.activate()
        panel.begin { [weak self] response in
            MainActor.assumeIsolated {
                guard let self, self.importPanel === panel else { return }
                self.importPanel = nil
                self.host.setImportPanelOpen(false)
                guard response == .OK, let url = panel.url else { return }
                self.host.importShuangpinCustom(from: url)
            }
        }
    }

    private func closeImportPanel() {
        guard let panel = importPanel else { return }
        importPanel = nil
        panel.cancel(nil)
        host.setImportPanelOpen(false)
    }
}
