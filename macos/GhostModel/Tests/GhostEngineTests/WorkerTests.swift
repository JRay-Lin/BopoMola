import Foundation
import GhostWire
import XCTest
@testable import GhostEngine

final class WorkerTests: XCTestCase {
    /// Computes until let go or cancelled.
    private final class SlowEngine: GhostWriting, @unchecked Sendable {
        let began = DispatchSemaphore(value: 0), go = DispatchSemaphore(value: 0), lock = NSLock()
        private var _asked: [String] = [], _forgotten = 0
        var asked: [String] { lock.withLock { _asked } }
        var forgotten: Int { lock.withLock { _forgotten } }
        func complete(_ prompt: String, cancelled: () -> Bool) throws -> (text: String, reused: Int)? {
            lock.withLock { _asked.append(prompt) }
            began.signal()
            while go.wait(timeout: .now() + 0.002) == .timedOut { if cancelled() { return nil } }
            if prompt == "bad" { throw GhostEngine.Failure(code: .load) }
            return cancelled() ? nil : (prompt + "!", 0)
        }
        func forget() { lock.withLock { _forgotten += 1 } }
    }
    private final class Log: @unchecked Sendable {
        private let lock = NSLock(); private var _all: [String] = []
        var all: [String] { lock.withLock { _all } }
        func add(_ s: String) { lock.withLock { _all.append(s) } }
        func wait(_ n: Int) { let end = Date() + 5; while all.count < n, Date() < end { usleep(1000) } }
    }
    private let engine = SlowEngine(), log = Log()
    private func ask(_ w: GhostWorker, _ id: UInt64, _ p: String) { w.complete(id: id, prompt: p) { [log] t, c, _, _ in log.add("\(id) \(c) \(t)") } }

    func testTheNewestTakesThePlaceOfTheOthers() {
        let w = GhostWorker(quit: {}) { [engine] in engine }
        ask(w, 1, "a"); engine.began.wait()
        ask(w, 2, "b"); ask(w, 3, "c")
        engine.began.wait(); engine.go.signal(); log.wait(3)
        XCTAssertEqual(Set(log.all), ["1 superseded ", "2 superseded ", "3 ok c!"]); XCTAssertEqual(engine.asked, ["a", "c"])
    }

    func testCancelAndForgetStopTheOneBeingComputed() {
        let w = GhostWorker(quit: {}) { [engine] in engine }
        ask(w, 1, "a"); engine.began.wait(); w.cancel(id: 1); log.wait(1)
        ask(w, 2, "b"); engine.began.wait(); w.cancel(id: 1)
        engine.go.signal(); log.wait(2)
        let before = engine.forgotten
        ask(w, 3, "c"); engine.began.wait(); w.forget(); log.wait(3)
        XCTAssertEqual(log.all, ["1 superseded ", "2 ok b!", "3 superseded "])
        let done = expectation(description: ""); w.prepare { _ in done.fulfill() }; wait(for: [done], timeout: 5)
        XCTAssertEqual(engine.forgotten, before + 1, "after the cancelled one, which could have filled it")
    }

    func testItForgetsSoonAndQuitsLater() {
        let quit = expectation(description: "quit"), begin = Date()
        let w = GhostWorker(forgetAfter: 0.1, quitAfter: 0.5, quit: { quit.fulfill() }) { [engine] in engine }
        ask(w, 1, "a"); engine.began.wait(); engine.go.signal(); log.wait(1)
        usleep(60_000); XCTAssertEqual(engine.forgotten, 0)
        usleep(250_000); XCTAssertEqual(engine.forgotten, 1)
        w.prepare { _ in }
        wait(for: [quit], timeout: 5)
        XCTAssertGreaterThan(Date().timeIntervalSince(begin), 0.8, "a sign of life starts the time again")
    }

    func testOldPromptsAreGoneEvenWhenTheTimerIsLate() {
        let w = GhostWorker(forgetAfter: 0.1, quit: {}) { [engine] in engine }
        // The next question arrives in time but behind a computation that outlasts the limit: no reuse.
        ask(w, 1, "a"); engine.began.wait(); usleep(150_000); ask(w, 2, "b")
        engine.began.wait(); XCTAssertEqual(engine.forgotten, 1); engine.go.signal(); log.wait(2)
        // Warming up is no reason to keep them.
        for _ in 0..<5 { usleep(40_000); w.prepare { _ in } }
        XCTAssertEqual(engine.forgotten, 2)
    }

    func testUnderMemoryPressureOnlyTheRunningOneIsFinished() {
        let quit = expectation(description: "quit")
        let w = GhostWorker(quit: { quit.fulfill() }) { [engine] in engine }
        ask(w, 1, "a"); engine.began.wait(); w.complete(id: 1, prompt: "b") { [log] _, c, _, _ in log.add("b \(c)") }
        w.give(); engine.go.signal(); log.wait(2)
        XCTAssertEqual(log.all, ["1 ok a!", "b memory"]); XCTAssertEqual(engine.asked, ["a"])
        wait(for: [quit], timeout: 5)
    }

    func testFailuresAreReportedAndLoadedAgain() {
        let tries = Log()
        let w = GhostWorker(quit: {}) { [engine] in tries.add("load"); if tries.all.count == 1 { throw GhostEngine.Failure(code: .missing) }; return engine }
        ask(w, 1, "a"); log.wait(1)
        ask(w, 2, "bad"); engine.go.signal(); log.wait(2)
        ask(w, 3, "c"); engine.go.signal(); log.wait(3)
        XCTAssertEqual(log.all, ["1 missing ", "2 load ", "3 ok c!"]); XCTAssertEqual(tries.all.count, 3)
        let low = GhostWorker(lowMemory: { true }, quit: {}) { [engine] in engine }
        ask(low, 4, "d"); log.wait(4); XCTAssertEqual(log.all.last, "4 memory ")
    }
}
