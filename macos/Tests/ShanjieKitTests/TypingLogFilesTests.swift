import XCTest
@testable import ShanjieKit

/// The typing log's files, in a temporary folder. All texts are made up.
final class TypingLogFilesTests: XCTestCase {
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var date = Date(timeIntervalSince1970: 1_800_000_000)  // 2027-01-15 08:00 UTC
        var now: Date { get { lock.withLock { date } } set { lock.withLock { date = newValue } } }
    }
    private var root = URL(fileURLWithPath: "/")
    private var dir: URL { root.appendingPathComponent("log") }
    private let clock = Clock()

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("typing-log-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        for d in [root, dir] { chmod(d.path, 0o700) }
        try FileManager.default.removeItem(at: root)
    }

    private func make(capacity: Int = TypingLogFiles.capacity) -> TypingLogFiles { TypingLogFiles(directory: dir, capacity: capacity, now: { [clock] in clock.now }) }
    private func record(_ text: String = "我想早點回家") -> TypingRecord {
        TypingRecord(t: Int(clock.now.timeIntervalSince1970), run: "a", s: 1, left: "", text: text, screens: [], asks: [])
    }
    private func names() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() }
    private func lines(_ name: String) throws -> [TypingRecord] {
        try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8).split(separator: "\n").map { try JSONDecoder().decode(TypingRecord.self, from: Data($0.utf8)) }
    }
    private func mode(_ path: String) -> mode_t { var i = stat(); lstat(path, &i); return i.st_mode & 0o777 }
    private func clear(_ f: TypingLogFiles) {
        let done = expectation(description: "cleared")
        f.clear { done.fulfill() }
        wait(for: [done], timeout: 10)
    }

    func testLinesPermissionsAndTheCount() throws {
        let f = make(); f.queue.sync {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.path), "nothing until something is written")
        f.append(record()); f.append(record("你好")); f.queue.sync {}
        XCTAssertEqual(names(), ["2027-01-15.jsonl"]); XCTAssertEqual(try lines(names()[0]).map(\.text), ["我想早點回家", "你好"])
        XCTAssertEqual(mode(dir.path), 0o700); XCTAssertEqual(mode(dir.appendingPathComponent(names()[0]).path), 0o600)
        XCTAssertEqual(try URL(fileURLWithPath: dir.path).resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        XCTAssertEqual(f.status.count, 2)
        let again = make(); again.queue.sync {}
        XCTAssertEqual(again.status.count, 2); XCTAssertEqual(again.status.bytes, f.status.bytes); XCTAssertGreaterThan(f.status.bytes, 0)
    }

    func testNinetyDays() throws {
        let f = make(); f.append(record()); f.queue.sync {}
        clock.now += 89 * 86_400; f.append(record()); f.queue.sync {}
        XCTAssertEqual(names(), ["2027-01-15.jsonl", "2027-04-14.jsonl"])
        // The next start, nothing typed.
        clock.now += 86_400
        let g = make(); g.queue.sync {}
        XCTAssertEqual(names(), ["2027-04-14.jsonl"]); XCTAssertEqual(g.status.count, 1)
        // The first record of a new day. Something that cannot be unlinked does not keep the others.
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("2027-01-01.jsonl"), withIntermediateDirectories: true)
        clock.now += 89 * 86_400; g.append(record()); g.queue.sync {}
        XCTAssertEqual(names(), ["2027-01-01.jsonl", "2027-07-13.jsonl"])
        try FileManager.default.removeItem(at: dir.appendingPathComponent("2027-01-01.jsonl"))
        // The clock went back: a later day would outstay its time.
        clock.now -= 5 * 86_400; let h = make(); h.queue.sync {}
        XCTAssertEqual(names(), []); XCTAssertEqual(h.status.count, 0)
    }

    func testTheOldestDayMakesRoom() throws {
        let one = try JSONEncoder().encode(record()).count + 40
        let f = make(capacity: one * 3)
        for _ in 0..<3 { f.append(record()); f.queue.sync {}; clock.now += 86_400 }
        XCTAssertEqual(names().count, 3)
        for _ in 0..<9 { f.append(record()) }; f.queue.sync {}
        XCTAssertEqual(names(), ["2027-01-18.jsonl"], "the oldest first, then today is full")
        XCTAssertLessThanOrEqual(f.status.bytes, one * 3); XCTAssertTrue(f.status.writeFailed)
        XCTAssertEqual(try lines(names()[0]).count, f.status.count)
    }

    func testAFailedWriteChangesNothingAndTheNextOneWorks() throws {
        let f = make(); f.append(record()); f.queue.sync {}
        let file = dir.appendingPathComponent(names()[0]), other = root.appendingPathComponent("other")
        try FileManager.default.moveItem(at: file, to: other)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
        f.append(record()); f.queue.sync {}
        XCTAssertTrue(f.status.writeFailed); XCTAssertEqual(try String(contentsOf: other, encoding: .utf8).split(separator: "\n").count, 1, "a link is not followed")
        unlink(file.path); chmod(dir.path, 0o500)
        f.append(record()); f.queue.sync {}
        XCTAssertFalse(f.status.writeFailed, "the folder's mode is put right"); XCTAssertEqual(try lines(names()[0]).count, 1)
    }

    func testALineCutOffByACrashIsDropped() throws {
        let f = make(); f.append(record()); f.queue.sync {}
        let file = dir.appendingPathComponent(names()[0])
        let h = try FileHandle(forWritingTo: file); try h.seekToEnd(); try h.write(contentsOf: Data(#"{"t":18"#.utf8)); try h.close()
        let g = make(); g.append(record("你好")); g.queue.sync {}
        XCTAssertEqual(try lines(names()[0]).map(\.text), ["我想早點回家", "你好"]); XCTAssertEqual(g.status.count, 2)
    }

    func testClear() throws {
        let f = make(); f.append(record()); f.queue.sync {}; clock.now += 86_400; f.append(record()); f.queue.sync {}
        try Data("x".utf8).write(to: dir.appendingPathComponent("anything.tmp"))
        let open = try FileHandle(forReadingFrom: dir.appendingPathComponent(names()[0]))
        for _ in 0..<20 { f.append(record()) }  // still waiting
        clear(f)
        XCTAssertEqual(names(), []); XCTAssertEqual(f.status.count, 0); XCTAssertEqual(f.status.bytes, 0); XCTAssertFalse(f.status.clearFailed)
        XCTAssertEqual(try open.readToEnd() ?? Data(), Data(), "the contents are gone where it was held open")
        f.append(record()); f.queue.sync {}; XCTAssertEqual(f.status.count, 1)
        chmod(dir.path, 0o500); clear(f)
        XCTAssertTrue(f.status.clearFailed, "never passed off as done")
        chmod(dir.path, 0o700); clear(f); XCTAssertFalse(f.status.clearFailed)
    }

    func testTheFolderIsNeverALink() throws {
        let other = root.appendingPathComponent("other"), kept = other.appendingPathComponent("kept.txt")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true); try Data("x".utf8).write(to: kept)
        try FileManager.default.createSymbolicLink(at: dir, withDestinationURL: other)
        let f = make(); f.append(record()); f.queue.sync {}; clear(f)
        XCTAssertTrue(f.status.clearFailed); XCTAssertEqual(try Data(contentsOf: kept), Data("x".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: other.path), ["kept.txt"])
    }

    func testAStuckDiskNeverHoldsTyping() throws {
        let f = make(); f.queue.suspend()
        let begin = ContinuousClock.now
        for _ in 0..<5_000 { f.append(record()) }
        XCTAssertLessThan(ContinuousClock.now - begin, .seconds(1))
        f.queue.resume(); f.queue.sync {}
        XCTAssertEqual(f.status.count, TypingLogFiles.maxWaiting)
    }
}
