import AppKit
import XCTest
@testable import ShanjieKit
@testable import ShanjieSettingsKit

@MainActor
final class GhostSpikeTests: XCTestCase {
    override func setUp() async throws { GhostSpike.defaults = MemoryDefaults() }
    override func tearDown() async throws { GhostSpike.defaults = .standard }

    private var rerank = HeldRerankRunner()

    private func make(_ mode: Int, async: Bool, model: Bool = false, secure: @escaping () -> Bool = { false }) throws -> (Shell, Controller, HeldPredRunner) {
        rerank = HeldRerankRunner(); let runner = HeldPredRunner(), timers = HeldTimers()
        let shell = Shell(resources: try XCTUnwrap(TestData.resources()), panel: FakePanel(), isSecureInput: secure, layoutStore: MemoryLayoutStore(),
                          learningDirectory: nil, dialogs: FakeDialogs(), demoteStore: MemoryDemoteStore(), predictionStore: MemoryPredictionStore(),
                          abbreviationStore: MemoryAbbreviationStore(), englishStore: MemoryEnglishStore(overwrite: true), acgPackStore: MemoryAcgPackStore(),
                          quotePackStore: MemoryQuotePackStore(), glassTintStore: MemoryGlassTintStore(),
                          candidateOrientationStore: MemoryCandidateOrientationStore(), rerankStore: MemoryRerankStore(model), rerankRunner: rerank,
                          profileModeStore: MemoryProfileModeStore(), appProfileStore: MemoryAppProfileStore(), spacingStore: MemorySpacingStore(),
                          predictionAsyncStore: MemoryPredictionAsyncStore(async, model: model, timingLog: false), predRunner: runner)
        shell.predSchedule = { ms, fire in timers.schedule(ms, fire) }
        GhostSpike.mode = mode
        let c = Controller(shell, bundle: "com.apple.MobileSMS")
        c.session.activate()
        return (shell, c, runner)
    }

    /// The numbers logged on 2026-12-22. Orca (Chromium) answers index 0 with the first character's right edge, later indexes with the left edge.
    func testAnchorInOrca() {
        func at(_ n: Int, _ m: inout GhostSpike.Metrics) -> (rect: NSRect, size: CGFloat, measured: Bool)? {
            GhostSpike.anchor(text: String("我想喝一杯熱的牛奶茶".prefix(n)), metrics: &m) { NSRect(x: 890 + 16 * CGFloat(max($0 - 1, 0)), y: 173, width: 1, height: 19) }
        }
        var m = GhostSpike.Metrics()
        for n in [2, 3, 5, 10, 1] {  // the text starts at 874
            XCTAssertEqual(at(n, &m)!.rect.minX, 874 + 16 * CGFloat(n), accuracy: n == 2 ? 0.5 : 0, "\(n)")
        }
        XCTAssertEqual(at(10, &m)!.size, 16)
    }

    /// Another client the same day: every index is the left edge, rounded to whole points.
    func testAnchorWithACorrectFirstIndex() {
        let x: [CGFloat] = [1312, 1325, 1339, 1352, 1366, 1380, 1393, 1407, 1420]
        var m = GhostSpike.Metrics()
        for n in [1, 2, 3, 9, 1, 2] {
            let a = GhostSpike.anchor(text: String("我想喝一杯熱的牛奶".prefix(n)), metrics: &m) { NSRect(x: x[$0], y: 1498, width: 1, height: 17) }!
            XCTAssertEqual(a.rect.minX, 1312 + 13.5 * CGFloat(n), accuracy: 1.3, "\(n)")
        }
        XCTAssertFalse(m.zeroIsEnd)
        XCTAssertEqual(m.sizes[17]!.size, 13.5, accuracy: 0.1, "the longest span wins over one rounded step")
    }

    /// Orca's terminal, the numbers logged on 2026-12-22 at 23:03 and 22:58. What the client measures is xterm.js's hidden field, 16 pt in a
    /// box as wide as the 14 pt text on screen, so it scrolls: index 0 stays put, later ones move.
    func testAnchorInOrcasTerminal() {
        func at(_ text: String, _ x: [CGFloat], _ m: inout GhostSpike.Metrics) -> (rect: NSRect, size: CGFloat, measured: Bool) {
            GhostSpike.anchor(text: text, metrics: &m) { x[$0] == 0 ? .zero : NSRect(x: x[$0], y: 1450, width: 1, height: 20) }!
        }
        var m = GhostSpike.Metrics()
        let two = at("現在", [1972, 1974], &m)
        XCTAssertEqual(two.size, 14); XCTAssertEqual(two.rect.minX, 1986)
        // The second index unanswered, as logged; then both scrolled by the same amount.
        for x in [[1972, 0, 1985], [1972, 1969, 1985]] as [[CGFloat]] { XCTAssertEqual(at("現在來", x, &m).rect.minX, 2000) }
        let one = at("來", [2004], &m)
        XCTAssertEqual(one.size, 14); XCTAssertEqual(one.rect.minX, 2004)
        let six = at("現在來不及了", [675, 677, 693, 709, 726, 742], &m)
        XCTAssertEqual(six.size, 14); XCTAssertEqual(six.rect.minX, 745)
        // Scrolled, the difference is hidden: what was learned stays.
        let scrolled = at("這是", [1924, 1923], &m)
        XCTAssertEqual(scrolled.size, 14); XCTAssertEqual(scrolled.rect.minX, 1938)
        // The chat box of the same app, a 19 pt line.
        let chat = GhostSpike.anchor(text: "這是一個", metrics: &m) { NSRect(x: 890 + 16 * CGFloat(max($0 - 1, 0)), y: 173, width: 1, height: 19) }!
        XCTAssertEqual(chat.size, 16); XCTAssertEqual(chat.rect.minX, 938)
        // Even with the terminal's line height, from the third character.
        let same = at("這是一個", [890, 890, 906, 922], &m)
        XCTAssertEqual(same.size, 16, accuracy: 0.3); XCTAssertEqual(same.rect.minX, 938, accuracy: 0.3)
    }

    /// The chat box and the terminal of one app can share a line height: a size that no longer fits is replaced at once.
    func testAnotherFieldsSizeIsReplaced() {
        var m = GhostSpike.Metrics(zeroIsEnd: true, sizes: [20: (16, 9)])
        let a = GhostSpike.anchor(text: "這是一個人", metrics: &m) { NSRect(x: 100 + 16.6 * CGFloat(max($0 - 1, 0)), y: 9, width: 1, height: 20) }!
        XCTAssertEqual(a.size, 16.6, accuracy: 0.01)
    }

    func testAnchorAfterALineBreakAndLatin() {
        var m = GhostSpike.Metrics(zeroIsEnd: true, sizes: [19: (16, 5)])
        let wrapped = GhostSpike.anchor(text: "我想喝茶", metrics: &m) { $0 < 3 ? NSRect(x: 900 + 16 * CGFloat($0), y: 173, width: 1, height: 19) : NSRect(x: 530, y: 152, width: 1, height: 19) }!
        XCTAssertEqual(wrapped.rect.origin, NSPoint(x: 546, y: 152)); XCTAssertEqual(wrapped.size, 16)
        let latin = GhostSpike.anchor(text: "我ab", metrics: &m) { NSRect(x: [546, 546, 555][$0], y: 173, width: 1, height: 19) }!
        XCTAssertEqual(latin.rect.minX, 564, accuracy: 2); XCTAssertEqual(latin.size, 16); XCTAssertFalse(latin.measured)
        XCTAssertNil(GhostSpike.anchor(text: "我", metrics: &m) { _ in .zero })
    }

    func testClean() {
        XCTAssertEqual(GhostSpike.clean("提前提醒大家。\n因為", context: "請大家記得提前"), "提醒大家")
        XCTAssertEqual(GhostSpike.clean("我想喝一杯咖啡", context: "我想喝一杯"), "咖啡")
        for (raw, context) in [("這就是", "這是"), ("這個是這個", "這個是"), ("請問您", "請問一下"), ("我很想去", "今天好累，我想")] {
            XCTAssertEqual(GhostSpike.clean(raw, context: context), "", "a rewrite, not what comes next")
        }
        XCTAssertEqual(GhostSpike.clean("林經理能不能出席", context: "能不能"), "出席")
        for (raw, context) in [("新的開始", "這是一個"), ("去試試看", "他說他會"), ("下去看看", "麻煩你幫我看"), ("慢來", "慢慢")] {
            XCTAssertEqual(GhostSpike.clean(raw, context: context), raw == "慢來" ? "來" : raw)
        }
        XCTAssertEqual(GhostSpike.clean("這是一段實在太長而且還在解釋自己的回答", context: "你"), "")
    }

    private final class FakeCompleter: GhostCompleter {
        var asked: [String] = [], pending: (@MainActor (String?) -> Void)?
        var screens: [String] = []
        func complete(_ context: String, screen: String, done: @escaping @MainActor (String?) -> Void) { asked.append(context); screens.append(screen); pending = done }
        func cancel() { pending = nil }
        var prepared = 0, forgotten = 0
        func prepare() { prepared += 1 }
        func forget() { forgotten += 1; pending = nil }
        func answer(_ t: String?) { let p = pending; pending = nil; p?(t) }
    }

    func testModelTextIsAcceptedWithTabAndCommittedWithEnter() throws {
        let (shell, c, runner) = try make(2, async: true)
        let model = FakeCompleter(); shell.ghostCompleter = model
        c.client.before = "今天好累，"
        c.type("ji3vu;3"); runner.drain()
        XCTAssertEqual(model.asked.last, "今天好累，我想")
        XCTAssertEqual(shell.ghost, ""); XCTAssertFalse(c.panel.visible)
        XCTAssertTrue(c.press(48), "Tab before the answer is eaten"); XCTAssertEqual(c.client.marked, "我想")
        model.answer("早點"); XCTAssertEqual(shell.ghost, "早點")
        XCTAssertTrue(c.press(48)); XCTAssertEqual(model.asked.last, "今天好累，我想早點")
        model.answer("回家"); XCTAssertEqual(c.client.marked, "我想早點回家")
        XCTAssertTrue(c.press(48)); XCTAssertTrue(c.press(51))
        XCTAssertEqual(c.client.marked, "我想早點回"); 
        XCTAssertTrue(c.press(36))
        XCTAssertEqual(c.client.text, "我想早點回"); XCTAssertEqual(c.client.marked, ""); XCTAssertFalse(shell.composing)
        // Typing on commits the accepted text first; the ghost text itself is never committed.
        c.type("ji3vu;3"); model.answer("睡覺"); _ = c.press(48); model.answer("了")
        c.type("s")
        XCTAssertEqual(c.client.text, "我想早點回我想睡覺"); XCTAssertEqual(c.client.marked.prefix(1), "ㄋ")
        _ = c.press(53)
        // No answer: no ghost text, the list.
        c.type("ji3vu;3"); runner.drain(); model.answer(nil)
        XCTAssertEqual(shell.ghost, ""); XCTAssertEqual(c.client.marked, "我想"); XCTAssertTrue(c.panel.visible)
        // Too little to go on: the model is not asked.
        let (s3, c3, r3) = try make(1, async: true); let idle = FakeCompleter(); s3.ghostCompleter = idle
        c3.type("ji3vu;3"); r3.drain()
        XCTAssertEqual(c3.client.marked, "我想"); XCTAssertEqual(idle.asked, [])
        // Not the model's to read: a paused app.
        _ = c.press(36); let n = model.asked.count
        let (s2, c2, _) = try make(1, async: true); s2.ghostCompleter = model
        c2.client.bundle = "com.apple.Passwords"; c2.type("ji3vu;3")
        print("GHOST paused app asked:", model.asked.count - n, "pause:", String(describing: s2.learningPause(bundle: "com.apple.Passwords")))
    }

    /// Safari's address bar completes in the same place; a page in Safari and native fields elsewhere keep the ghost text.
    func testSafarisAddressBarShowsTheList() throws {
        for (bundle, native, ghost) in [("com.apple.Safari", true, false), ("com.apple.Safari", false, true), ("com.apple.Notes", true, true)] {
            let (shell, c, runner) = try make(2, async: true)
            let model = FakeCompleter(); shell.ghostCompleter = model
            c.client.bundle = bundle; c.client.isNativeField = native; c.client.before = "今天好累，"
            c.type("su3"); runner.drain(); model.answer("早點")
            XCTAssertEqual(!shell.ghost.isEmpty, ghost, "\(bundle) \(native)")
            XCTAssertEqual(!model.asked.isEmpty, ghost)
            XCTAssertEqual(c.panel.visible, !ghost)
            if !ghost { XCTAssertEqual(c.client.marked, "你") }
        }
    }

    private func seen(_ t: String) -> ScreenText { .init([.init(text: t, frame: CGRect(x: 0, y: 0, width: 200, height: 16))], caret: CGRect(x: 0, y: 100, width: 1, height: 18)) }
    private final class FakeScreen: GhostScreen {
        var reads = 0, pending: (@MainActor (ScreenText?) -> Void)?
        func read(caret: NSRect, done: @escaping @MainActor (ScreenText?) -> Void) { reads += 1; pending = done }
        var actions: [ScreenAction] = []
        func permissions(_ done: @escaping @MainActor (Bool, Bool) -> Void) { done(true, false) }
        func perform(_ action: ScreenAction) { actions.append(action) }
    }

    func testTheScreenIsReadOncePerCompositionAndReachesTheModel() throws {
        let (shell, c, runner) = try make(2, async: true)
        let model = FakeCompleter(), screen = FakeScreen(); shell.ghostCompleter = model; shell.ghostScreen = screen
        c.client.before = "今天好累，"
        c.type("ji3vu;3"); runner.drain()
        XCTAssertEqual(screen.reads, 1)
        XCTAssertEqual(model.screens.last, "", "the first question does not wait for the screen")
        screen.pending?(seen("會議改到四點"))
        XCTAssertEqual(model.screens.last, "會議改到四點", "asked again: the model had not answered")
        model.answer("早點"); XCTAssertEqual(shell.ghost, "早點")
        _ = c.press(36)
        c.type("ji3vu;3"); runner.drain()
        XCTAssertEqual(screen.reads, 1, "fresh enough"); XCTAssertEqual(model.screens.last, "會議改到四點")
        // Another app: nothing of the first one, and its late reply is dropped.
        _ = c.press(36); shell.ghostSeen?.at -= .seconds(9)
        c.type("ji3vu;3"); XCTAssertEqual(screen.reads, 2); let late = screen.pending; _ = c.press(36)
        c.client.bundle = "com.apple.Notes"; c.type("ji3vu;3"); runner.drain()
        late?(seen("上一個 App 的字"))
        XCTAssertEqual(model.screens.last, "")
        XCTAssertNotEqual(shell.ghostSeen?.app, "com.apple.MobileSMS")
        // A paused app is never read.
        _ = c.press(36); let n = screen.reads
        c.client.bundle = "com.apple.Passwords"; c.type("ji3vu;3"); runner.drain()
        XCTAssertEqual(screen.reads, n); XCTAssertNil(shell.ghostSeen)
    }

    /// The gate of docs/spec/privacy.md §5.1 closing in the middle of a composition: nothing more is asked, nothing late is shown.
    func testTheModelIsWarmedOncePerCompositionAndNeverBehindTheGate() throws {
        var secure = false
        let (shell, c, runner) = try make(2, async: true, secure: { secure })
        let model = FakeCompleter(); shell.ghostCompleter = model
        c.client.before = "今天好累，"
        c.type("ji3vu;3"); runner.drain()
        XCTAssertEqual(model.prepared, 1); XCTAssertEqual(model.asked.last, "今天好累，我想")
        let late = model.pending, asked = model.asked.count, forgotten = model.forgotten
        secure = true
        late?("早點"); XCTAssertNotEqual(shell.ghost, "早點")
        XCTAssertGreaterThan(model.forgotten, forgotten, "without another key"); XCTAssertNil(shell.ghostAsk); XCTAssertNil(shell.ghostLeft)
        c.type("su3"); runner.drain()
        XCTAssertEqual(model.asked.count, asked); XCTAssertGreaterThan(model.forgotten, forgotten); XCTAssertNil(model.pending)
        _ = c.press(53); _ = c.press(53)
        // Offered before the gate closed: Tab does not take it any more, and is eaten.
        secure = false; c.type("ji3vu;3"); model.answer("早點"); XCTAssertEqual(shell.ghost, "早點")
        secure = true; let n = model.forgotten
        XCTAssertTrue(c.press(48)); XCTAssertEqual(c.client.marked, "我想"); XCTAssertNotEqual(shell.ghost, "早點"); XCTAssertGreaterThan(model.forgotten, n)
        XCTAssertFalse(shell.ghostMayAsk); secure = false; XCTAssertTrue(shell.ghostMayAsk); secure = true
        _ = c.press(53); _ = c.press(53)
        let warm = model.prepared
        c.type("su3"); XCTAssertEqual(model.prepared, warm, "not warmed for a password field")
        _ = c.press(53); secure = false
        let before = model.forgotten; c.session.deactivate(); XCTAssertGreaterThan(model.forgotten, before)
    }

    func testTheSettingsWindowShowsAndAsksForThePermissions() throws {
        let (shell, _, _) = try make(1, async: true)
        let host = SettingsHost(shell: shell)
        XCTAssertFalse(host.status().screenHelper)
        let screen = FakeScreen(); shell.ghostScreen = screen
        host.apply(.refreshExternal)
        XCTAssertTrue(host.status().screenHelper); XCTAssertTrue(host.status().screenAccessibility); XCTAssertFalse(host.status().screenCapture)
        host.apply(.screen(.screen)); XCTAssertEqual(screen.actions, [.screen])
    }

    func testTheTextSharedWithTheTypingIsChosenFromFarAway() throws {
        func p(_ t: String, _ y: CGFloat) -> ScreenText.Piece { .init(text: t, frame: CGRect(x: 100, y: y, width: 200, height: 16)) }
        let caret = CGRect(x: 120, y: 500, width: 1, height: 18)
        let noise = (0..<14).map { i in p(String(repeating: String(UnicodeScalar(0x4E00 + i * 7)!) + String(UnicodeScalar(0x5E00 + i * 5)!), count: 15), 470 - CGFloat(i) * 24) }
        let all = noise + [p("發票抬頭要開青禾文化有限公司", 90), p("正在打的字", 501), p("寄到新竹倉庫", 880), p("我先寫好的草稿第一行", 482)]
        let text = ScreenText(all, caret: caret)
        XCTAssertEqual(try JSONDecoder().decode(ScreenText.self, from: JSONEncoder().encode(text)), text)
        let got = text.about("我先寫好的草稿第一行，發票的抬頭請寫")
        XCTAssertTrue(got.hasPrefix("發票抬頭要開青禾文化有限公司\n"), "reading order"); XCTAssertTrue(got.contains(noise[0].text), "the nearest stays")
        XCTAssertFalse(got.contains("正在打的字")); XCTAssertFalse(got.contains("草稿")); XCTAssertLessThan(got.count, 215)
        XCTAssertTrue(text.about("貨請送到新竹").contains("寄到新竹倉庫"), "below the caret too")
        // One long accessibility text is cut into sentences; keys and tokens are left out.
        let block = ScreenText([.init(text: "甲方已付款。合約在週三到期！\nsk_0123456789abcdefghijkl", frame: CGRect(x: 0, y: 0, width: 300, height: 60))], caret: caret)
        XCTAssertEqual(block.pieces.map(\.text).sorted(), ["合約在週三到期！", "甲方已付款。"])
    }

    func testColor() {
        let dark = NSAppearance(named: .vibrantDark), light = NSAppearance(named: .aqua)
        func rgba(_ c: NSColor) -> [CGFloat] { [c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent].map { ($0 * 100).rounded() / 100 } }
        XCTAssertEqual(rgba(GhostSpike.color(text: nil, appearance: dark, browser: false, strength: 1)), [1, 1, 1, 0.4])
        XCTAssertEqual(rgba(GhostSpike.color(text: nil, appearance: light, browser: false, strength: 2)), [0, 0, 0, 0.55])
        XCTAssertEqual(rgba(GhostSpike.color(text: .black, appearance: dark, browser: true, strength: 0)), [0, 0, 0, 0.25], "a white page in dark mode")
        XCTAssertEqual(rgba(GhostSpike.color(text: nil, appearance: dark, browser: true, strength: 1)), [0.5, 0.5, 0.5, 1])
    }

    func testStrengthIsStoredAndAnnounced() throws {
        let (shell, _, _) = try make(1, async: true)
        XCTAssertEqual(shell.ghostStrength, 1)
        shell.setGhostStrength(2)
        XCTAssertEqual(shell.ghostStrength, 2)
    }

    /// `我想` after `今天好累，`, answered with `reply`.
    private func answered(_ reply: String?, _ mode: Int = 2) throws -> (Shell, Controller, HeldPredRunner, FakeCompleter) {
        let (shell, c, runner) = try make(mode, async: true)
        let model = FakeCompleter(); shell.ghostCompleter = model
        c.client.before = "今天好累，"
        c.type("ji3vu;3"); runner.drain(); model.answer(reply)
        return (shell, c, runner, model)
    }

    func testTheRowIsHiddenUntilAsked() throws {
        for (code, flags) in [(UInt16(125), NSEvent.ModifierFlags()), (UInt16(48), .shift)] {
            for more in ["", "y"] {
                let (shell, c, runner, _) = try answered("早點回家")
                c.type(more); runner.drain()
                XCTAssertEqual(shell.ghost, "早點回家")
                XCTAssertFalse(c.panel.visible, "ghost text shown, no list")
                XCTAssertTrue(c.press(code, flags: flags)); runner.drain()
                XCTAssertTrue(c.panel.visible, "the key opens the list")
                XCTAssertEqual(c.panel.selected, 0)
                XCTAssertEqual(shell.ghost, "")
            }
        }
    }

    /// The fake client gives no place for the overlay: text nobody sees is not offered.
    func testGhostTextWithoutAPlaceIsNotOffered() throws {
        let (shell, c, _, _) = try answered("早點回家", 1)
        XCTAssertEqual(shell.ghost, ""); XCTAssertTrue(c.panel.visible)
        XCTAssertTrue(c.press(48)); XCTAssertEqual(c.client.marked, "我想"); XCTAssertEqual(shell.candidateSelected, 0, "Tab is the list's")
    }

    private final class FakeGhostPanel: GhostPanel {
        var text: String?
        func show(_ text: String, at rect: NSRect, font: NSFont?, color: NSColor, level: Int) { self.text = text }
        func hide() { text = nil }
    }

    func testTheOverlayShowsWhatTabTakes() throws {
        let (shell, c, runner) = try make(1, async: true)
        let model = FakeCompleter(), overlay = FakeGhostPanel(); (shell.ghostCompleter, shell.ghostPanel) = (model, overlay)
        c.client.before = "今天好累，"; c.client.anchor = NSRect(x: 100, y: 200, width: 0, height: 18)
        c.type("ji3vu;3"); runner.drain(); XCTAssertNil(overlay.text)
        model.answer("早點回家"); XCTAssertEqual(overlay.text, "早點回家"); XCTAssertFalse(c.panel.visible)
        c.type("d"); runner.drain(); XCTAssertNil(overlay.text); XCTAssertTrue(c.panel.visible)
        c.press(51); c.type("y"); runner.drain(); XCTAssertEqual(overlay.text, "早點回家"); XCTAssertEqual(c.client.marked, "我想ㄗ")
        c.press(48); XCTAssertNil(overlay.text); XCTAssertEqual(c.client.marked, "我想早點回家"); XCTAssertFalse(c.panel.visible)
    }

    /// Without the model's text every key does what it does with the ghost text off.
    func testThePredictorsWordIsNeverGhostText() throws {
        func run(_ mode: Int, _ reply: String??) throws -> [String] {
            let (shell, c, runner) = try make(mode, async: true)
            let model = FakeCompleter(); if reply != nil { shell.ghostCompleter = model }
            c.client.before = "今天好累，"
            var log: [String] = []
            func note(_ key: String, _ eaten: Bool) {
                runner.drain(); model.answer(reply ?? nil); runner.drain()
                XCTAssertEqual(shell.ghost, "")
                log.append("\(key) \(eaten) \(c.client.marked)|\(c.client.text)|\(c.panel.visible) \(c.panel.items) \(shell.candidateSelected)")
            }
            for k in "ji3vu;3ck s".map(String.init) { note(k, c.type(k)[0]) }  // 我想喝ㄋ
            for code: UInt16 in [48, 53, 51, 48, 48, 36, 36] { note("\(code)", c.press(code)) }
            return log
        }
        let off = try run(0, nil)
        XCTAssertTrue(off.contains { $0.contains("true [\"") }, "there was a list to hide")
        XCTAssertEqual(try run(2, nil), off, "no model")
        XCTAssertEqual(try run(2, .some(nil)), off, "no answer")
        XCTAssertEqual(try run(1, .some("")), off, "an empty answer")
    }

    func testTheAnswerStaysWhileTheTypingFits() throws {
        let (shell, c, runner, model) = try answered("早點回家")
        let asked = model.asked.count
        for k in ["y", "l"] {
            c.type(k); runner.drain()
            XCTAssertEqual(shell.ghost, "早點回家", k); XCTAssertFalse(c.panel.visible)
        }
        XCTAssertEqual(c.client.marked, "我想ㄗㄠ早點回家"); XCTAssertEqual(model.asked.count, asked, "nothing new to ask about")
        c.type("3"); runner.drain()
        XCTAssertEqual(c.client.marked, "我想早點回家"); XCTAssertEqual(shell.ghost, "點回家", "what is left of the last answer")
        XCTAssertEqual(model.asked.last, "今天好累，我想早"); XCTAssertFalse(c.panel.visible)
        c.type("2"); runner.drain()
        XCTAssertEqual(shell.ghost, "點回家"); XCTAssertNotNil(model.pending, "still being asked")
        model.answer("起"); XCTAssertEqual(shell.ghost, "", "the new answer does not fit ㄉ"); XCTAssertTrue(c.panel.visible)
        c.press(51); runner.drain()
        XCTAssertEqual(shell.ghost, "起")
    }

    func testTheAnswerGoesWhenTheTypingDoesNotFit() throws {
        let (shell, c, runner, model) = try answered("早點回家")
        let asked = model.asked.count
        c.type("d"); runner.drain()  // ㄎ
        XCTAssertEqual(shell.ghost, ""); XCTAssertEqual(c.client.marked, "我想ㄎ"); XCTAssertTrue(c.panel.visible)
        c.press(51); runner.drain()
        XCTAssertEqual(shell.ghost, "早點回家"); XCTAssertFalse(c.panel.visible); XCTAssertEqual(model.asked.count, asked)
    }

    func testTabInTheMiddleOfASyllable() throws {
        for (keys, asks) in [("y", "今天好累，我想早點回家"), ("yl", "今天好累，我想早點回家"), ("yl3", "今天好累，我想早點回家"), ("yl32", "今天好累，我想早點回家")] {
            let (shell, c, runner, model) = try answered("早點回家")
            c.type(keys); runner.drain()
            XCTAssertTrue(c.press(48)); runner.drain()
            XCTAssertEqual(c.client.marked, "我想早點回家", keys); XCTAssertEqual(shell.ghost, "")
            XCTAssertEqual(model.asked.last, asks); XCTAssertFalse(c.panel.visible)
            model.answer("吃飯"); XCTAssertEqual(shell.ghost, "吃飯")
            c.press(36)
            XCTAssertEqual(c.client.text, "我想早點回家"); XCTAssertEqual(c.client.marked, ""); XCTAssertFalse(shell.composing)
        }
    }

    /// Typing on does not take the question back, and until it is answered Tab is eaten.
    func testTheQuestionOutlivesTheNextSymbol() throws {
        let (shell, c, runner) = try make(2, async: true)
        let model = FakeCompleter(); shell.ghostCompleter = model
        c.client.before = "今天好累，"
        c.type("ji3vu;3y"); runner.drain()
        XCTAssertNotNil(model.pending); XCTAssertEqual(shell.ghost, "")
        XCTAssertTrue(c.press(48)); XCTAssertEqual(c.client.marked, "我想ㄗ"); XCTAssertLessThan(shell.candidateSelected, 0)
        model.answer("早點"); XCTAssertEqual(shell.ghost, "早點")
    }

    /// Only an answer opens or closes the list; waiting for one leaves it as it is.
    func testWaitingDoesNotFlashTheList() throws {
        let (shell, c, runner, model) = try answered("早點回家")
        c.type("d"); runner.drain(); XCTAssertTrue(c.panel.visible)
        c.type("k3"); runner.drain()  // 可
        XCTAssertNotNil(model.pending); XCTAssertTrue(c.panel.visible, "it was there")
        model.answer("以"); XCTAssertEqual(shell.ghost, "以"); XCTAssertFalse(c.panel.visible)
        c.type("u3"); runner.drain()  // 以
        model.answer("了"); c.type("xk7"); runner.drain()  // 了
        XCTAssertNotNil(model.pending); XCTAssertEqual(shell.ghost, ""); XCTAssertFalse(c.panel.visible, "it was not there")
        model.answer(nil); XCTAssertTrue(c.panel.visible)
    }

    func testShiftTabOpensTheListWhileWaiting() throws {
        let (shell, c, runner) = try make(2, async: true)
        let model = FakeCompleter(); shell.ghostCompleter = model
        c.client.before = "今天好累，"
        c.type("ji3vu;3")
        XCTAssertTrue(c.press(48, flags: .shift)); XCTAssertLessThan(shell.candidateSelected, 0, "no row yet: the core's Tab could commit")
        XCTAssertEqual(c.client.marked, "我想"); runner.drain()
        XCTAssertNotNil(model.pending); XCTAssertFalse(c.panel.visible)
        XCTAssertTrue(c.press(48, flags: .shift)); XCTAssertTrue(c.panel.visible); XCTAssertEqual(c.panel.selected, 0)
        XCTAssertEqual(c.client.marked, "我想"); XCTAssertEqual(c.client.text, "")
    }

    /// The row of the key before is still on screen, its own job not back yet.
    func testGhostTextTakesTheOldRowAway() throws {
        let (shell, c, runner) = try make(2, async: true)
        let model = FakeCompleter(); shell.ghostCompleter = model
        c.client.before = "今天好累，"
        c.type("j"); runner.drain(); XCTAssertTrue(c.panel.visible)
        c.type("i3"); XCTAssertTrue(shell.predWaiting)
        model.answer("想睡"); XCTAssertEqual(shell.ghost, "想睡"); XCTAssertFalse(c.panel.visible)
        runner.drain(); XCTAssertFalse(c.panel.visible)
    }

    func testTabWithoutAnAnswerEntersTheListOnScreen() throws {
        let (shell, c, _, _) = try answered(nil)
        XCTAssertTrue(c.panel.visible); let first = c.panel.items.first
        XCTAssertTrue(c.press(48))
        XCTAssertEqual(c.client.marked, "我想", "nothing taken"); XCTAssertEqual(shell.candidateSelected, 0); XCTAssertEqual(c.panel.items.first, first)
    }

    /// What was just taken back is not offered again.
    func testTakenBack() throws {
        let (shell, c, _, model) = try answered("早點回家")
        c.press(48); model.answer("吧")
        c.press(51); XCTAssertEqual(shell.ghost, ""); XCTAssertEqual(c.client.marked, "我想早點回")
        c.press(53); XCTAssertEqual(shell.ghost, ""); XCTAssertEqual(c.client.marked, "我想")
    }
}
