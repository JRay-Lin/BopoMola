import AppKit
import XCTest
@testable import ShanjieKit
@testable import ShanjieSettingsKit

final class MemoryTypingSink: TypingLogSink, @unchecked Sendable {
    var records: [TypingRecord] = [], clears = 0, status = TypingLogStatus()
    func append(_ record: TypingRecord) { records.append(record); status.count += 1 }
    func clear(_ done: @escaping @MainActor @Sendable () -> Void) { clears += 1; records = []; status.count = 0; MainActor.assumeIsolated { done() } }
}

/// What the shell hands to the typing log, through the real core. All texts are made up.
@MainActor
final class TypingLogTests: XCTestCase {
    override func setUp() async throws { GhostSpike.defaults = MemoryDefaults() }
    override func tearDown() async throws { GhostSpike.defaults = .standard }

    private final class Completer: GhostCompleter {
        var pending: (@MainActor (String?) -> Void)?
        func complete(_ context: String, screen: String, done: @escaping @MainActor (String?) -> Void) { pending = done }
        func cancel() { pending = nil }
        func answer(_ t: String?) { let p = pending; pending = nil; p?(t) }
    }
    private final class Screen: GhostScreen {
        var pending: (@MainActor (ScreenText?) -> Void)?
        func read(caret: NSRect, done: @escaping @MainActor (ScreenText?) -> Void) { pending = done }
        var answer: (@MainActor (FieldKind) -> Void)?
        func field(_ done: @escaping @MainActor (FieldKind) -> Void) { answer = done }
        func permissions(_ done: @escaping @MainActor (Bool, Bool) -> Void) {}
        func perform(_ action: ScreenAction) {}
    }
    private struct Rig { let shell: Shell; let c: Controller; let sink: MemoryTypingSink; let model: Completer; let screen: Screen }

    private var saved: [Bool] = []

    private func make(_ mode: Int = 2, secure: @escaping () -> Bool = { false }) throws -> Rig {
        let shell = Shell(resources: try XCTUnwrap(TestData.resources()), panel: FakePanel(), isSecureInput: secure, layoutStore: MemoryLayoutStore(),
                          learningDirectory: nil, dialogs: FakeDialogs(), demoteStore: MemoryDemoteStore(), englishStore: MemoryEnglishStore(overwrite: true), acgPackStore: MemoryAcgPackStore(),
                          quotePackStore: MemoryQuotePackStore(), glassTintStore: MemoryGlassTintStore(),
                          candidateOrientationStore: MemoryCandidateOrientationStore(), rerankStore: MemoryRerankStore(false), rerankRunner: HeldRerankRunner(),
                          profileModeStore: MemoryProfileModeStore(), appProfileStore: MemoryAppProfileStore(), spacingStore: MemorySpacingStore())
        GhostSpike.mode = mode
        let sink = MemoryTypingSink(), model = Completer(), screen = Screen()
        saved = []
        shell.typingLog = TypingLog(sink: sink, enabled: true, save: { [weak self] in self?.saved.append($0) }, now: { Date(timeIntervalSince1970: 1_800_000_000) })
        (shell.ghostCompleter, shell.ghostScreen) = (model, screen)
        let c = Controller(shell, bundle: "com.apple.MobileSMS")
        c.client.before = "今天好累，"
        c.session.activate()
        return Rig(shell: shell, c: c, sink: sink, model: model, screen: screen)
    }

    private func seen(_ t: String) -> ScreenText { .init([.init(text: t, frame: CGRect(x: 0, y: 0, width: 200, height: 16))], caret: CGRect(x: 0, y: 100, width: 1, height: 18)) }
    private let woxiang = "ji3vu;3", ni = "su3", hao = "cl3"

    func testASentCompositionIsOneRecord() throws {
        let r = try make()
        r.c.type(woxiang)
        r.screen.pending?(seen("會議改到四點"))
        r.model.answer("早點回家")
        XCTAssertEqual(r.sink.records, [], "nothing before it is sent")
        r.c.press(36)
        let one = try XCTUnwrap(r.sink.records.first); XCTAssertEqual(r.sink.records.count, 1)
        XCTAssertEqual(one.left, "今天好累，"); XCTAssertEqual(one.text, "我想"); XCTAssertEqual(one.t, 1_800_000_000)
        XCTAssertEqual(one.screens, ["會議改到四點"])
        XCTAssertEqual(one.asks.last, .init(at: 2, scr: 0, ghost: "早點回家"), "asked again for the screen's sake: one entry")
        XCTAssertEqual(one.asks.filter { $0.at == 2 }.count, 1)
        // What was typed instead is in the next record, which continues this one.
        r.c.type(ni + hao); r.c.press(36)
        let two = r.sink.records[1]
        XCTAssertEqual([two.run, two.left, two.text], [one.run, "今天好累，我想", "你好"]); XCTAssertEqual(two.s, one.s)
        // Another field.
        r.c.session.activate(); r.c.type(woxiang); r.c.press(36)
        XCTAssertNotEqual(r.sink.records[2].s, one.s)
    }

    /// The record says what the model was given: the line in Orca's chat box, the Han tail in its terminal.
    func testTheLeftTextInOrcaIsTheOneTheModelGot() throws {
        for (kind, left) in [(FieldKind.text, "這個功能不確定"), (.terminal, "確定")] {
            let r = try make(); r.c.client.bundle = "com.stablyai.orca"; r.c.client.before = "這個功能不確定"
            r.c.type("j"); r.screen.answer?(kind); r.c.type("i3vu;3"); r.c.press(36)
            XCTAssertEqual(r.sink.records.map(\.left), [left]); XCTAssertEqual(r.sink.records.first?.asks.last?.at, 2)
        }
    }

    func testAcceptedAndTypedPast() throws {
        let r = try make()
        r.c.type(woxiang); r.model.answer("早點回家"); r.c.press(48); r.model.answer("睡覺")
        r.c.press(51)  // 家 taken back
        r.c.press(36)
        let one = r.sink.records[0]
        XCTAssertEqual(one.text, "我想早點回")
        XCTAssertEqual(one.asks.first { $0.at == 2 }, .init(at: 2, ghost: "早點回家", tab: true))
        XCTAssertFalse(one.asks.contains { $0.at == 6 }, "asked after a text that was not kept")
        // Not accepted: what follows `at` is what was typed.
        r.c.type(woxiang); r.model.answer("早點"); r.c.type(ni); r.c.press(36)
        let two = r.sink.records[1]
        XCTAssertEqual(two.text, "我想你"); XCTAssertEqual(two.asks.first { $0.at == 2 }, .init(at: 2, ghost: "早點"))
    }

    func testAcceptedInTheMiddleOfASyllable() throws {
        let r = try make()
        r.c.type(woxiang); r.model.answer("早點回家"); r.c.type("y"); r.c.press(48); r.c.press(36)
        XCTAssertEqual(r.sink.records[0].text, "我想早點回家")
        XCTAssertEqual(r.sink.records[0].asks.filter { $0.at == 2 }, [.init(at: 2, ghost: "早點回家", tab: true)])
        // What was left of the answer before was drawn, and is what Tab took.
        r.c.type(woxiang); r.model.answer("早點回家"); r.c.type("yl3"); r.c.press(48); r.c.press(36)
        XCTAssertEqual(r.sink.records[1].text, "我想早點回家")
        XCTAssertEqual(r.sink.records[1].asks.filter { $0.at < 6 && $0.at > 1 }, [.init(at: 2, ghost: "早點回家"), .init(at: 3, ghost: "點回家", tab: true)])
    }

    /// The screen's text comes while the rest of the answer before is shown: one entry, and it says so even when no new answer comes.
    func testAskedAgainWhileTheRestIsShown() throws {
        let r = try make()
        r.c.type(woxiang); r.model.answer("早點回家"); r.c.type("yl3")
        r.screen.pending?(seen("會議改到四點")); r.model.answer(nil); r.c.press(36)
        XCTAssertEqual(r.sink.records[0].asks.filter { $0.at == 3 }, [.init(at: 3, scr: 0, ghost: "點回家")])
    }

    /// Answered, but what was typed by then did not fit: never drawn.
    func testAnAnswerThatDidNotFitWasNotShown() throws {
        let r = try make()
        r.c.type(woxiang + "d"); r.model.answer("早點"); r.c.type("k3"); r.c.press(36)
        XCTAssertEqual(r.sink.records[0].asks.filter { $0.at == 2 }, [.init(at: 2)])
    }

    func testGhostTextThatWasNotDrawnIsNotShown() throws {
        let r = try make(1)  // the fake client gives no place for the overlay
        r.c.type(woxiang); r.model.answer("早點"); r.c.press(36)
        XCTAssertNil(r.sink.records[0].asks.last?.ghost)
    }

    func testWithoutGhostTextTheSentenceIsStillKept() throws {
        let r = try make(0)
        r.c.type(woxiang); r.c.press(36)
        XCTAssertEqual(r.sink.records.map(\.text), ["我想"]); XCTAssertEqual(r.sink.records[0].asks, []); XCTAssertEqual(r.sink.records[0].screens, [])
    }

    func testDiscardedCompositionsAreNotKept() throws {
        let r = try make()
        r.c.type(woxiang); r.c.press(53); r.c.press(53)
        XCTAssertFalse(r.shell.composing); XCTAssertEqual(r.sink.records, [])
    }

    func testTheGate() throws {
        var secure = false
        let r = try make(secure: { secure })
        for close in 0..<4 {
            secure = close == 0
            r.c.type("ji3")
            if close == 1 { secure = true; r.c.type("vu;3"); secure = false } else { r.c.type("vu;3") }  // open again before it is sent
            if close == 2 { secure = true; r.model.answer("早點"); secure = false }
            if close == 3 { secure = true }
            r.c.press(36); secure = false
            XCTAssertFalse(r.shell.composing); XCTAssertEqual(r.sink.records, [], "closed at \(close)")
        }
        for bundle in ["com.apple.Passwords", "", nil] {
            r.c.client.bundle = bundle; r.c.type(woxiang); r.c.press(36)
            XCTAssertEqual(r.sink.records, [], bundle ?? "nil")
        }
        r.c.client.bundle = "com.apple.MobileSMS"; r.c.type(woxiang); r.c.press(36)
        XCTAssertEqual(r.sink.records.count, 1)
    }

    /// With the ghost text off, only the gate of each key is left to see it.
    func testClosedForOneKeyWithoutGhostText() throws {
        var secure = false
        let r = try make(0, secure: { secure })
        r.c.type("ji3"); secure = true; r.c.type("vu;3"); secure = false; r.c.press(36)
        XCTAssertFalse(r.shell.composing); XCTAssertEqual(r.sink.records, [])
    }

    /// Whichever look at the gate during Enter finds it closed, and only that one, nothing is kept: at the key, before and after the insert.
    func testClosedForAnyOneLookDuringEnter() throws {
        // The last three: an earlier one belongs to the Shift toggle, not to this gate.
        func kept(closedAt look: Int) throws -> (records: Int, looks: Int) {
            var looks = 0, closed = -1
            let r = try make(0, secure: { looks += 1; return looks == closed })
            r.c.type(woxiang); (looks, closed) = (0, look); r.c.press(36)
            return (r.sink.records.count, looks)
        }
        let open = try kept(closedAt: -1)
        XCTAssertEqual(open.records, 1)
        for look in open.looks - 2 ... open.looks { XCTAssertEqual(try kept(closedAt: look).records, 0, "look \(look) of \(open.looks)") }
    }

    /// The field turns secure as the text goes in: looked at again before the hand-over.
    func testTheGateAfterTheInsert() throws {
        var secure = false
        let r = try make(secure: { secure })
        r.c.type(woxiang); r.c.client.onInsert = { secure = true }; r.c.press(36); secure = false
        r.c.type(woxiang); r.c.client.onInsert = { [unowned c = r.c.client] in c.bundle = "com.apple.Passwords" }; r.c.press(36)
        XCTAssertEqual(r.sink.records, [])
    }

    func testEnglishAndLongTokens() {
        let sink = MemoryTypingSink(), log = TypingLog(sink: sink, enabled: true, save: { _ in })
        func send(_ left: String, _ text: String) { log.begin(left: left); log.sent(text, rest: "", allowed: true) }
        send("", "hunter2"); send("", "，。"); send("", "金鑰是sk_0123456789abcdefghij")
        XCTAssertEqual(sink.records, [])
        send("網址https://example.com/abcdef然後", "用Mac開會")
        XCTAssertEqual(sink.records.map { [$0.left, $0.text] }, [["然後", "用Mac開會"]])
    }

    func testEnglishTypedDirectlyIsNotKept() throws {
        let r = try make()
        r.shell.applyShiftToggle(true); r.shell.asciiApps.insert("com.apple.MobileSMS"); r.c.session.syncAscii(bundle: "com.apple.MobileSMS")
        XCTAssertTrue(r.shell.engineAscii)
        r.c.type("abc"); r.c.press(36)
        XCTAssertEqual(r.sink.records, [])
    }

    func testAPartSentOnTheWay() {
        let sink = MemoryTypingSink(), log = TypingLog(sink: sink, enabled: true, save: { _ in })
        log.begin(left: "甲")
        log.ask(typed: "我想", screen: "畫面"); log.ask(typed: "我想喝", screen: ""); log.ask(typed: "我要", screen: "別的")
        log.sent("我", rest: "想喝", allowed: true)
        log.sent("想喝茶", rest: "", allowed: true)
        XCTAssertEqual(sink.records.map { [$0.left, $0.text] }, [["甲", "我"], ["甲我", "想喝茶"]])
        XCTAssertEqual(sink.records[0].asks, []); XCTAssertEqual(sink.records[0].screens, [])
        XCTAssertEqual(sink.records[1].asks, [.init(at: 1, scr: 0), .init(at: 2)], "asked about what stayed; the text changed after the third question")
        XCTAssertEqual(sink.records[1].screens, ["畫面"])
        log.sent("沒有開頭", rest: "", allowed: true); XCTAssertEqual(sink.records.count, 2)
    }

    func testTheSwitchAndTheClear() throws {
        let r = try make()
        let log = try XCTUnwrap(r.shell.typingLog)
        r.c.type(woxiang); log.setEnabled(false); r.c.press(36)
        r.c.type(woxiang); log.setEnabled(true); r.c.press(36)
        XCTAssertEqual(r.sink.records, [], "typed before it was turned on"); XCTAssertEqual(saved, [false, true])
        r.c.type(woxiang); log.clear {}; r.c.press(36)
        XCTAssertEqual(r.sink.records, [], "typed before the clear"); XCTAssertEqual(r.sink.clears, 1)
    }

    func testTheSettingsWindow() throws {
        let r = try make()
        r.c.type(woxiang); r.c.press(36)
        let model = SettingsModel(shell: r.shell)
        XCTAssertEqual(model.status.typingLog?.count, 1); XCTAssertEqual(model.status.typingLog?.on, true)
        model.setTypingLog(false); XCTAssertEqual(model.status.typingLog?.on, false); XCTAssertEqual(saved, [false])
        model.clearTypingLog(); XCTAssertEqual(model.status.typingLog?.count, 0); XCTAssertEqual(r.sink.clears, 1)
        r.shell.typingLog = nil; model.refreshExternal()
        XCTAssertNil(model.status.typingLog, "any other build: no section")
    }
}
