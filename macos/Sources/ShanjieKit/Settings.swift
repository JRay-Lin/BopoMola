import AppKit
import Combine

/// The input method's side of the settings window (SETTINGS-PROC-1 §1.2): it builds the snapshot, status and update state the
/// window shows from `Shell` and `Updates`, and applies the window's commands through the same `Shell` setters and stores as the
/// input menu. Every command reaching here is already a closed, in-range Swift value (`SettingsCommand.decode`); nothing here
/// trusts the other side for more than that (an app profile must be one of `Shell.appProfiles`, a diagnostics copy must name
/// the preview this side exported). It logs nothing.
@MainActor
public final class SettingsHost {
    private let shell: Shell
    /// Every event for the window: snapshots after a change, status after an external read, the 關於 page's state, a preview.
    public var onEvent: ((SettingsEvent) -> Void)?
    /// What the window used to read from the input method's own bundle (§1.2): set once by the app.
    public var models: [ModelRow] = []
    public var location = InstallLocation.user
    public var displayName = "善解"
    /// Where 複製 puts the diagnostics (the app: the general pasteboard; the tests: a fake).
    public var pasteboard: DiagPasteboard = NSPasteboard.general

    private var observer: NSObjectProtocol?
    private var updatesSink: AnyCancellable?
    /// The diagnostics preview this side exported (§1.6 P2-7): only its id may be copied, and only while `DiagLog.clears` is unchanged.
    private var preview: (id: Int, text: String, clears: Int)?

    public init(shell: Shell) {
        self.shell = shell
        observer = NotificationCenter.default.addObserver(forName: Shell.didChangeSettings, object: shell, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.sendSnapshot() }
        }
        updatesSink = shell.updates?.objectWillChange.sink { [weak self] _ in
            // objectWillChange fires before the value changes: read it on the next turn.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.sendUpdates() } }
        }
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    /// Everything the window shows, for a fresh connection.
    public func sendAll() {
        sendSnapshot()
        sendStatus()
        sendUpdates()
    }

    public func sendSnapshot() { onEvent?(.snapshot(snapshot())) }
    public func sendStatus() { onEvent?(.status(status())) }
    public func sendUpdates() { onEvent?(.updates(updatesState())) }

    public func snapshot() -> SettingsSnapshot {
        var s = SettingsSnapshot()
        let bools: [(BoolSetting, Bool)] = [
            (.prediction, shell.predictionOn), (.simplifiedOutput, shell.simplifiedOutputOn), (.speedFirst, shell.speedFirstOn),
            (.browserFirstSyllable, shell.browserFirstSyllableOn), (.abbreviation, shell.abbreviationOn),
            (.english, shell.englishOn), (.englishRawPreedit, shell.englishRawPreeditOn), (.tone3, shell.tone3On),
            (.englishOverwrite, shell.englishOverwriteOn), (.englishKeyOrder, shell.englishKeyOrderOn),
            (.englishReversalGuard, shell.englishReversalGuardOn), (.demote, shell.demoteOn), (.rerank, shell.rerankOn),
            (.acgPack, shell.acgPackOn), (.quotePack, shell.quotePackOn), (.itPack, shell.itPackOn), (.beautyPack, shell.beautyPackOn),
            (.memePack, shell.memePackOn), (.medicalPack, shell.medicalPackOn), (.legalPack, shell.legalPackOn),
            (.astroPack, shell.astroPackOn), (.acgmemePack, shell.acgmemePackOn), (.shiftEnterCommitOnly, shell.shiftEnterCommitOnly),
            (.shiftToggle, shell.shiftToggleOn), (.halfPunct, shell.halfPunctOn), (.ctrlPunct, shell.ctrlPunctOn), (.symbolMenu, shell.symbolMenuOn),
            (.spacing, shell.spacingOn), (.candidateVertical, shell.candidateVertical), (.candidateForward, shell.candidateForward),
        ]
        for (k, v) in bools { s.setBool(k, v) }
        s.browserFirstSyllableEnabled = shell.browserFirstSyllableEnabled
        s.englishRawPreeditEnabled = shell.englishRawPreeditEnabled
        s.fuzzyFlags = shell.fuzzyFlags
        s.abbreviationEnabled = shell.abbreviationEnabled
        s.englishOverwriteEnabled = shell.englishOverwriteEnabled
        s.englishKeyOrderEnabled = shell.englishKeyOrderEnabled
        s.englishReversalGuardEnabled = shell.englishReversalGuardEnabled
        s.rerankEnabled = shell.rerankEnabled
        s.rerankLevel = shell.rerankLevel
        s.rerankLevelEnabled = shell.rerankLevelEnabled
        s.shiftSide = shell.shiftSide
        s.punctLayout = shell.punctLayout
        s.halfPunctMask = shell.halfPunctMask
        s.spaceBehavior = shell.spaceBehavior
        s.glassTint = shell.glassTint
        s.ghostStrength = shell.ghostStrength
        s.profileMode = shell.profileMode
        s.appProfiles = shell.appProfiles.keys.sorted().map { AppProfileRow(bundle: $0, chat: shell.appProfiles[$0] == Shell.chat) }
        s.showsAbbreviation = shell.showsAbbreviation
        s.acgDataDate = shell.acgDataDate
        s.models = models
        s.location = location
        s.displayName = displayName
        s.versionText = shell.updates?.versionText ?? Updates.versionText(nil)
        return s
    }

    /// SPIKE screen context: the helper's last answer; asked again on every `refreshExternal`.
    private var screenPermissions: (accessibility: Bool, screen: Bool)?

    /// State the Shell does not announce: secure input, the backup flag (a resourceValues read), the core's write status, the log.
    public func status() -> SettingsStatus {
        var s = SettingsStatus()
        s.backupExcluded = shell.backupExcluded
        s.pausedSecure = shell.isSecureInput()
        s.screenHelper = screenPermissions != nil
        s.screenAccessibility = screenPermissions?.accessibility ?? false
        s.screenCapture = screenPermissions?.screen ?? false
        s.unavailable = shell.learningUnavailable
        s.diagLog = shell.diag.enabled
        s.diagLogEmpty = shell.diag.isEmpty
        s.typingLog = shell.typingLog?.status
        return s
    }

    public func updatesState() -> UpdatesState? {
        guard let u = shell.updates else { return nil }
        var s = UpdatesState()
        s.checking = u.checking
        s.lastCheck = u.lastCheck
        s.result = u.result
        s.available = u.available
        s.autoCheck = u.autoCheck
        s.notifyEnabled = u.notifyEnabled
        s.showsPermissionLine = u.showsPermissionLine
        return s
    }

    /// One command from the window. `hello` is the connection's business, not handled here.
    public func apply(_ c: SettingsCommand) {
        switch c {
        case .hello: break
        case .set(let change): apply(change)
        case .clearLearning: shell.confirmAndClear { [weak self] in self?.sendStatus() }  // the "cannot save" row may change
        case .setBackupExcluded(let on):
            shell.setBackupExcluded(on)
            sendStatus()  // not read on the change notification
        case .removeAppProfile(let bundle):
            // Only one of the stored profiles; anything else is dropped (§1.2).
            guard shell.appProfiles[bundle] != nil else { return }
            shell.removeAppProfile(bundle)
        case .setDiagLog(let on):
            shell.diag.enabled = on
            sendStatus()
        case .diagPreview:
            // Random, so a later connection cannot name an earlier connection's preview (§1.6 P2-7); within 2^53 for JSON.
            let id = Int.random(in: 1...(1 << 53))
            let text = Self.fitted(shell.diag.export(version: shell.updates?.version ?? "0.0.0"), id: id)
            preview = (id, text, shell.diag.clears)
            onEvent?(.diagPreview(id: id, text: text))
        case .copyDiag(let id):
            // The very text the sheet showed, and nothing when the log was emptied since (turned off, or off and on, outside the
            // window): those entries are gone. Either way the preview is spent.
            if let p = preview, p.id == id, shell.diag.clears == p.clears { DiagLog.copy(p.text, to: pasteboard) }
            preview = nil
        case .closeDiagPreview: preview = nil
        case .checkNow: shell.updates?.checkNow()
        case .setAutoCheck(let on): shell.updates?.setAutoCheck(on)
        case .setNotify(let on): shell.updates?.setNotify(on)
        case .install:
            // Only while an update is on offer (§1.2): the check decided, not the window.
            guard let u = shell.updates, u.available != nil else { return }
            u.install()
        case .openNotificationSettings: shell.updates?.openNotificationSettings()
        case .screen(let a): shell.ghostScreen?.perform(a)
        case .setTypingLog(let on):
            shell.typingLog?.setEnabled(on)
            sendStatus()
        case .clearTypingLog: shell.typingLog?.clear { [weak self] in self?.sendStatus() }
        case .resetHalfPunctMask: shell.applyHalfPunctMask(CoreEngine.halfPunctDefaultMask)
        case .refreshExternal:
            sendStatus()
            shell.ghostScreen?.permissions { [weak self] accessibility, screen in
                self?.screenPermissions = (accessibility, screen)
                self?.sendStatus()
            }
            // docs/spec/install-and-update.md §3.8: the user may have just changed it in System Settings and come back.
            shell.updates?.refreshPermission()
        }
    }

    private func apply(_ c: SettingChange) {
        switch c {
        case .bool(let k, let on): applyBool(k, on)
        case .rerankLevel(let l): shell.applyRerankLevel(l)
        case .shiftSide(let s): shell.setShiftSide(s)
        case .punctLayout(let p): shell.applyPunctLayout(p)
        case .spaceBehavior(let b): shell.applySpaceBehavior(b)
        case .profileMode(let m): shell.setProfileMode(m)
        case .fuzzy(let bit, let on):
            let b = UInt32(1) << UInt32(bit)
            shell.applyFuzzy(on ? shell.fuzzyFlags | b : shell.fuzzyFlags & ~b)
        case .halfPunctBit(let bit, let on):
            let b = UInt32(1) << UInt32(bit)
            shell.applyHalfPunctMask(on ? (shell.halfPunctMask | b) : (shell.halfPunctMask & ~b))
        case .glassTint(let v): shell.setGlassTint(v)
        case .ghostStrength(let v): shell.setGhostStrength(v)
        }
    }

    private func applyBool(_ k: BoolSetting, _ on: Bool) {
        switch k {
        case .prediction: shell.applyPrediction(on)
        case .simplifiedOutput: shell.setSimplifiedOutput(on)
        case .speedFirst: shell.setSpeedFirst(on)
        case .browserFirstSyllable: shell.setBrowserFirstSyllable(on)
        case .abbreviation: shell.applyAbbreviation(on)
        case .english: shell.applyEnglish(on)
        case .englishRawPreedit: shell.applyEnglishRawPreedit(on)
        case .tone3: shell.applyTone3(on)
        case .englishOverwrite: shell.applyEnglishOverwrite(on)
        case .englishKeyOrder: shell.applyEnglishKeyOrder(on)
        case .englishReversalGuard: shell.applyEnglishReversalGuard(on)
        case .demote: shell.applyDemote(on)
        case .rerank: shell.applyRerank(on)
        case .acgPack: shell.setAcgPack(on)
        case .quotePack: shell.setQuotePack(on)
        case .itPack: shell.setItPack(on)
        case .beautyPack: shell.setBeautyPack(on)
        case .memePack: shell.setMemePack(on)
        case .medicalPack: shell.setMedicalPack(on)
        case .legalPack: shell.setLegalPack(on)
        case .astroPack: shell.setAstroPack(on)
        case .acgmemePack: shell.setAcgmemePack(on)
        case .shiftEnterCommitOnly: shell.setShiftEnterCommitOnly(on)
        case .shiftToggle: shell.applyShiftToggle(on)
        case .halfPunct: shell.applyHalfPunct(on)
        case .ctrlPunct: shell.applyCtrlPunct(on)
        case .symbolMenu: shell.applySymbolMenu(on)
        case .spacing: shell.setSpacing(on)
        case .candidateVertical: shell.applyCandidateVertical(on)
        case .candidateForward: shell.applyCandidateForward(on)
        }
    }

    /// The export as the preview line can carry it: the settings program ends on a line over `SettingsWire.maxLineToSettings`, so
    /// the oldest entries go (the first line, the header, stays) until the encoded event fits. Typical logs fit whole.
    static func fitted(_ text: String, id: Int) -> String {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while true {
            let t = lines.joined(separator: "\n")
            let over = SettingsEvent.diagPreview(id: id, text: t).encoded().count + 1 - SettingsWire.maxLineToSettings
            guard over > 0, lines.count > 2 else { return t }
            // At least one line; roughly as many as the overflow needs, so a 230 KB log takes a few passes, not hundreds.
            var drop = 0, bytes = 0
            while 1 + drop < lines.count - 1, bytes < over { bytes += lines[1 + drop].utf8.count + 1; drop += 1 }
            lines.removeSubrange(1..<(1 + max(1, drop)))
        }
    }

    /// The connection is gone (window closed, program ended or abandoned): drop what belonged to it.
    public func disconnected() {
        preview = nil
    }
}

/// The in-process backend: the model talks to a `SettingsHost` directly. Used by the tests (through the real C core), never by
/// the shipping input method, which runs the window in the settings program.
@MainActor
public final class LocalSettingsBackend: SettingsBackend {
    public let host: SettingsHost
    public var onEvent: ((SettingsEvent) -> Void)?

    public init(host: SettingsHost) {
        self.host = host
        host.onEvent = { [weak self] e in self?.onEvent?(e) }
    }

    public func send(_ command: SettingsCommand) {
        host.apply(command)
        // Synchronous like the old in-process model: every command is followed by the values it changed.
        host.sendSnapshot()
    }
}

extension SettingsModel {
    /// A model over the in-process backend (tests).
    public convenience init(shell: Shell) {
        let backend = LocalSettingsBackend(host: SettingsHost(shell: shell))
        self.init(backend: backend)
        backend.host.sendAll()
    }

    /// The in-process host behind a model made by `init(shell:)` (tests: the pasteboard).
    public var localHost: SettingsHost? { (backend as? LocalSettingsBackend)?.host }

    /// 複製 into `pasteboard` (tests).
    public func copyDiagPreview(to pasteboard: DiagPasteboard) {
        localHost?.pasteboard = pasteboard
        copyDiagPreview()
    }
}
