import Darwin
import XCTest
@testable import ShanjieKit
@testable import ShanjieSettingsKit

/// SETTINGS-PROC-1 §1.2 on the input method's end of the pipes: a reader that takes nothing is given up after the stall limit
/// (a timer decides, not the next message); a reader that keeps taking something is not; nothing but a matching `hello` comes
/// first; one read's settings keep only the newest value per key. No child process: both pipes end in this test.
@MainActor
final class SettingsPipeTests: XCTestCase {
    /// The test's ends: `childIn` reads what the pipe sends, `childOut` writes the "child's" lines.
    private struct Ends { let pipe: SettingsPipe; let childIn: Int32; let childOut: Int32 }
    private var opened: [Int32] = []

    override func tearDown() async throws {
        for fd in opened { Darwin.close(fd) }
        opened = []
    }

    private func make(stall: TimeInterval, hello: Bool = true) throws -> Ends {
        var a: [Int32] = [-1, -1], b: [Int32] = [-1, -1]
        XCTAssertEqual(Darwin.pipe(&a), 0)
        XCTAssertEqual(Darwin.pipe(&b), 0)
        opened += [a[0], b[1]]
        // getpid() is never signalled: reaped = true below.
        let p = SettingsPipe(pid: getpid(), toChild: a[1], fromChild: b[0], stallLimit: stall)
        p.reaped = true
        p.onHello = { v, build in v == SettingsWire.protocolVersion && build == "test" }
        let e = Ends(pipe: p, childIn: a[0], childOut: b[1])
        p.start()
        if hello {
            let shaken = expectation(description: "handshake")
            p.onHandshake = { shaken.fulfill() }
            write(e, .hello(protocolVersion: SettingsWire.protocolVersion, build: "test"))
            await_(shaken)
        }
        return e
    }

    private func write(_ e: Ends, _ c: SettingsCommand) {
        var line = c.encoded()
        line.append(0x0A)
        _ = line.withUnsafeBytes { Darwin.write(e.childOut, $0.baseAddress, $0.count) }
    }

    private func await_(_ x: XCTestExpectation, _ timeout: TimeInterval = 3) {
        wait(for: [x], timeout: timeout)
    }

    /// Fills the pipe (64 KiB on macOS, step 0) with previews nobody reads.
    private func fill(_ p: SettingsPipe) {
        let text = String(repeating: "x", count: 30_000)
        for i in 0..<6 { p.send(.diagPreview(id: i, text: text)) }
    }

    func testAReaderThatTakesNothingIsGivenUpAfterTheLimit() throws {
        let e = try make(stall: 0.3)
        let closed = expectation(description: "closed")
        e.pipe.onClosed = { closed.fulfill() }
        let t0 = Date()
        fill(e.pipe)
        await_(closed)
        XCTAssertFalse(e.pipe.isOpen)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(t0), 0.3)
    }

    func testAReaderThatKeepsTakingSomethingIsNotGivenUp() throws {
        let e = try make(stall: 0.3)
        var closedAt: Date?
        e.pipe.onClosed = { closedAt = Date() }
        fill(e.pipe)
        // Read 1 KiB every 0.1 s for 1.2 s: each read lets a write go out, which restarts the clock.
        let fd = e.childIn
        let reading = expectation(description: "reading")
        DispatchQueue.global().async {
            var buf = [UInt8](repeating: 0, count: 1024)
            for _ in 0..<12 {
                usleep(100_000)
                _ = read(fd, &buf, buf.count)
            }
            reading.fulfill()
        }
        await_(reading)
        XCTAssertNil(closedAt, "given up while the reader was still taking bytes")
        XCTAssertTrue(e.pipe.isOpen)
        // Then it stops reading: given up.
        let closed = expectation(description: "closed after the reader stops")
        e.pipe.onClosed = { closed.fulfill() }
        await_(closed)
    }

    func testNothingButAMatchingHelloComesFirst() throws {
        let e = try make(stall: 2, hello: false)
        let closed = expectation(description: "closed")
        e.pipe.onClosed = { closed.fulfill() }
        write(e, .checkNow)
        await_(closed)

        let m = try make(stall: 2, hello: false)
        let closed2 = expectation(description: "closed on a mismatch")
        m.pipe.onClosed = { closed2.fulfill() }
        write(m, .hello(protocolVersion: SettingsWire.protocolVersion, build: "other"))
        await_(closed2)
    }

    func testNoEventGoesOutBeforeTheHandshake() throws {
        let e = try make(stall: 2, hello: false)
        e.pipe.send(.close)
        e.pipe.send(.hello(protocolVersion: SettingsWire.protocolVersion, build: "test"))
        usleep(100_000)
        var buf = [UInt8](repeating: 0, count: 4096)
        _ = fcntl(e.childIn, F_SETFL, O_NONBLOCK)
        let n = read(e.childIn, &buf, buf.count)
        XCTAssertGreaterThan(n, 0)
        let lines = String(decoding: buf[0..<max(n, 0)], as: UTF8.self).split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
        guard case .hello = try SettingsEvent.decode(Data(lines[0].utf8)) else { return XCTFail("not hello: \(lines[0])") }
        e.pipe.close()
    }

    func testOneReadKeepsTheNewestValuePerSettingAndTheOrderOfTheRest() {
        let tints: [SettingsCommand] = (0..<20).map { .set(.glassTint(Double($0) / 20)) }
        let input: [SettingsCommand] = [.set(.bool(.english, true))] + tints + [.checkNow, .set(.bool(.english, false)),
                                                                                 .set(.fuzzy(bit: 1, on: true)), .set(.fuzzy(bit: 2, on: true)), .checkNow]
        let out = SettingsPipe.coalesced(input)
        XCTAssertEqual(out.map { $0.encoded() }, ([
            .set(.glassTint(19.0 / 20)), .checkNow, .set(.bool(.english, false)),
            .set(.fuzzy(bit: 1, on: true)), .set(.fuzzy(bit: 2, on: true)), .checkNow,
        ] as [SettingsCommand]).map { $0.encoded() })
    }
}
