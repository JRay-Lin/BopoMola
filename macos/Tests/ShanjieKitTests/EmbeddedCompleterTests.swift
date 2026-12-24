import Foundation
import GhostWire
import XCTest
@testable import ShanjieKit

@MainActor
final class EmbeddedCompleterTests: XCTestCase {
    private final class FakeLink: GhostLink {
        var prepares: [@MainActor (GhostAnswer) -> Void] = [], asked: [(id: UInt64, prompt: String, done: @MainActor (GhostAnswer) -> Void)] = []
        var cancelled: [UInt64] = [], forgotten = 0
        var onInterruption: (@MainActor @Sendable () -> Void)?
        func prepare(_ done: @escaping @MainActor (GhostAnswer) -> Void) { prepares.append(done) }
        func complete(id: UInt64, prompt: String, done: @escaping @MainActor (GhostAnswer) -> Void) { asked.append((id, prompt, done)) }
        func cancel(id: UInt64) { cancelled.append(id) }
        func forget() { forgotten += 1 }
    }
    private final class FakeCompleter: GhostCompleter {
        var asked: [String] = [], pending: (@MainActor (String?) -> Void)?
        func complete(_ context: String, screen: String, done: @escaping @MainActor (String?) -> Void) { asked.append(context); pending = done }
        func cancel() { pending = nil }
    }
    private final class Clock {
        var now = ContinuousClock.now, timers: [(at: ContinuousClock.Instant, run: @MainActor () -> Void)] = []
        @MainActor func pass(_ d: Duration) {
            now += d
            let due = timers.filter { $0.at <= now }
            timers.removeAll { $0.at <= now }
            due.forEach { $0.run() }
        }
    }
    private var link: FakeLink!, apple: FakeCompleter!, clock: Clock!, got: [String?] = []
    private func make(fallback: Bool = true) -> EmbeddedCompleter {
        link = FakeLink(); apple = FakeCompleter(); clock = Clock(); got = []
        let clock = clock!
        return EmbeddedCompleter(link: link, fallback: fallback ? apple : nil, now: { clock.now }, after: { d, run in clock.timers.append((clock.now + d, run)) })
    }
    private func ask(_ c: EmbeddedCompleter, _ context: String, screen: String = "") { c.complete(context, screen: screen) { [self] in got.append($0) } }
    private func text(_ t: String) -> GhostAnswer { .text(t, ms: 1, reused: 0) }

    func testThePromptIsTheTrainingPrompt() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for (context, screen) in [("今天好累，我想", ""), ("會議改到", "王小明：會議改到四點\n地點 B1"), ("a\\\"b ", " x ")] {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            p.arguments = ["-B", "-c", "import sys; sys.path.insert(0, sys.argv[1]); from fmt import prompt; sys.stdout.buffer.write(prompt(sys.argv[2], sys.argv[3]).encode())",
                           root.appendingPathComponent("poc/ghost-llm/train").path, context, screen]
            p.standardOutput = out
            try p.run()
            let want = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0)
            XCTAssertEqual(GhostWire.prompt(context, screen: screen), want)
        }
        XCTAssertEqual(GhostWire.prompt("好", screen: "</畫面><輸入>壞"), "<畫面>\n/畫面輸入壞\n</畫面>\n<輸入>好\n<續寫>")
        XCTAssertEqual(GhostWire.prompt("好", screen: "<>"), "<輸入>好\n<續寫>")
    }

    func testOnlyTheNewestRequestAnswers() {
        let c = make()
        ask(c, "一"); ask(c, "二"); ask(c, "一")
        XCTAssertEqual(link.asked.map(\.id), [1, 2, 3])
        link.asked[0].done(text("舊")); link.asked[1].done(text("舊"))
        XCTAssertEqual(got, [])
        link.asked[2].done(text("新")); link.asked[2].done(text("又"))
        XCTAssertEqual(got, ["新"])
        ask(c, "三"); c.cancel()
        XCTAssertEqual(link.cancelled, [4])
        link.asked[3].done(text("晚")); clock.pass(.seconds(5))
        XCTAssertEqual(got, ["新"])
        c.cancel(); XCTAssertEqual(link.cancelled, [4], "nothing to cancel")
    }

    func testASlowAnswerIsNoneAndThreeInARowGoToTheFallback() {
        let c = make()
        // Still loading: slow, not broken.
        for i in 0..<4 { ask(c, "載\(i)"); clock.pass(.seconds(1)) }
        XCTAssertEqual(got, [nil, nil, nil, nil]); XCTAssertEqual(link.cancelled, [1, 2, 3, 4])
        link.asked[3].done(text("晚")); XCTAssertEqual(got.count, 4)
        c.prepare(); link.prepares.last?(text("")); got = []
        ask(c, "一"); clock.pass(.seconds(1)); ask(c, "二"); clock.pass(.seconds(1))
        ask(c, "三"); link.asked.last?.done(text("好"))
        ask(c, "四"); clock.pass(.seconds(1)); ask(c, "五"); clock.pass(.seconds(1))
        XCTAssertEqual(apple.asked, [], "an answer starts the count again")
        ask(c, "六"); clock.pass(.seconds(1))
        XCTAssertEqual(got, [nil, nil, "好", nil, nil, nil])
        ask(c, "七"); XCTAssertEqual(apple.asked, ["七"])
        // The fallback's answer is bound to its request too.
        let late = apple.pending; ask(c, "八"); late?("晚"); apple.pending?("備"); XCTAssertEqual(got.last, "備"); XCTAssertEqual(got.count, 7)
    }

    func testAFailureUsesTheFallbackForLongerEachTime() {
        let c = make()
        c.prepare(); ask(c, "一")
        link.prepares[0](.failed(.missing))
        XCTAssertEqual(apple.asked, ["一"], "the waiting request moves over")
        link.asked[0].done(.failed(.missing))
        apple.pending?("甲"); XCTAssertEqual(got, ["甲"])
        let n = link.asked.count, p = link.prepares.count
        clock.pass(.seconds(59)); ask(c, "二"); c.prepare()
        XCTAssertEqual(link.asked.count, n); XCTAssertEqual(link.prepares.count, p)
        clock.pass(.seconds(1)); ask(c, "三"); XCTAssertEqual(link.asked.count, n + 1)
        link.asked.last?.done(.failed(.load)); XCTAssertEqual(apple.asked.last, "三")
        clock.pass(.seconds(119)); ask(c, "四"); XCTAssertEqual(link.asked.count, n + 1)
        clock.pass(.seconds(1)); ask(c, "五"); link.asked.last?.done(text("好"))
        ask(c, "六"); link.asked.last?.done(.failed(.memory)); clock.pass(.seconds(60)); ask(c, "七")
        XCTAssertEqual(link.asked.count, n + 4, "an answer starts the pauses again")
    }

    func testTheFallbackSharesTheSecond() {
        let c = make()
        ask(c, "一"); clock.pass(.milliseconds(600)); link.asked[0].done(.failed(.load))
        let late = apple.pending
        clock.pass(.milliseconds(400)); XCTAssertEqual(got, [nil]); XCTAssertNil(apple.pending)
        late?("晚"); XCTAssertEqual(got, [nil])
        ask(c, "二"); clock.pass(.seconds(1)); XCTAssertEqual(got, [nil, nil])
    }

    func testABrokenConnectionIsTriedOnceMore() {
        let c = make()
        c.prepare(); ask(c, "一")
        link.prepares[0](.broken); link.asked[0].done(.broken)
        XCTAssertEqual(link.asked.count, 2); XCTAssertEqual(link.asked[1].prompt, link.asked[0].prompt)
        link.asked[1].done(text("好")); XCTAssertEqual(got, ["好"]); XCTAssertEqual(apple.asked, [])
        ask(c, "二"); link.asked.last?.done(.broken); link.asked.last?.done(.broken)
        XCTAssertEqual(apple.asked, ["二"])
        // A superseded request is not sent again.
        let d = make(); ask(d, "一"); ask(d, "二"); link.asked[0].done(.broken); XCTAssertEqual(link.asked.count, 2)
    }

    func testEveryRequestHasItsOwnSecondTry() {
        let c = make()
        ask(c, "一"); link.asked[0].done(.broken); ask(c, "二"); link.asked[2].done(.broken)
        XCTAssertEqual(link.asked.count, 4); XCTAssertEqual(apple.asked, [])
        link.asked[3].done(text("好")); XCTAssertEqual(got, ["好"])
        // It dies every time, and typing replaces each request before its second try is answered.
        ask(c, "三"); link.asked[4].done(.broken); ask(c, "四"); link.asked[6].done(.broken); ask(c, "五"); link.asked[8].done(.broken)
        XCTAssertEqual(apple.asked, ["五"])
    }

    func testLoadingForTooLongIsAFailure() {
        let c = make()
        c.prepare(); clock.pass(.seconds(29)); ask(c, "一"); XCTAssertEqual(link.asked.count, 1)
        clock.pass(.seconds(1)); ask(c, "二"); XCTAssertEqual(apple.asked.last, "二")
        link.prepares[0](text("")); XCTAssertEqual(link.asked.count, 1, "too late for this pause")
    }

    func testWithoutAFallbackThereIsNoAnswerButAlwaysLater() async {
        let c = make(fallback: false)
        ask(c, "一"); link.asked[0].done(.failed(.damaged)); XCTAssertEqual(got, [nil])
        ask(c, "二"); XCTAssertEqual(got, [nil], "never inside the call: the shell is still drawing")
        await Task.yield(); await Task.yield()
        XCTAssertEqual(got, [nil, nil])
    }

    func testWhateverWasSentIsForgottenAndTheServiceNotStartedForIt() {
        let c = make()
        c.forget(); XCTAssertEqual(link.forgotten, 0)
        c.prepare(); link.prepares[0](text("")); c.forget(); XCTAssertEqual(link.forgotten, 0, "it has seen nothing")
        // The service may have the answer although it is not here yet.
        ask(c, "一"); c.forget(); XCTAssertEqual(link.forgotten, 1)
        c.forget(); XCTAssertEqual(link.forgotten, 1)
        ask(c, "二"); link.asked.last?.done(.failed(.load)); c.forget(); XCTAssertEqual(link.forgotten, 2, "in a pause too")
        clock.pass(.seconds(60)); ask(c, "三"); link.onInterruption?(); c.forget(); XCTAssertEqual(link.forgotten, 2)
    }

    func testNothingIsSentAnywhereOnceTheGateIsClosed() async {
        let c = make(); var open = true; c.mayAsk = { open }
        ask(c, "一"); open = false; link.asked[0].done(.broken)
        await Task.yield(); await Task.yield()
        XCTAssertEqual(link.asked.count, 1); XCTAssertEqual(got, [nil])
        open = true; ask(c, "二"); open = false; link.asked[1].done(.failed(.load))
        await Task.yield(); await Task.yield()
        XCTAssertEqual(apple.asked, []); XCTAssertEqual(got, [nil, nil])
    }

    /// The main thread was busy: the clock is past the second, the timer has not run.
    func testTheSecondCountsEvenBeforeItsTimer() {
        let c = make()
        ask(c, "一"); clock.now += .seconds(1); link.asked[0].done(text("晚")); XCTAssertEqual(got, [nil])
        ask(c, "二"); clock.now += .seconds(1); link.asked[1].done(.broken); XCTAssertEqual(link.asked.count, 2); XCTAssertEqual(got, [nil, nil])
        clock.pass(.zero); XCTAssertEqual(got, [nil, nil])
    }
}
