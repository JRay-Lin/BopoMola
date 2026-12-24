import Foundation
import GhostWire
import XCTest
@testable import GhostEngine

/// Needs data/ghost/ghost-1.7b-v3 and build/mlx.metallib (scripts/spike-screen.sh makes it). reference.json: tokens from Hugging Face
/// `tokenizers`, answers from mlx-lm with the same model file; the texts are invented.
final class EngineTests: XCTestCase {
    struct Reference: Decodable {
        struct Tokens: Decodable { let text: String; let ids: [Int] }
        struct Answer: Decodable { let context: String; let screen: String; let text: String }
        let tokens: [Tokens]; let answers: [Answer]
    }
    static let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    static let root = here.appendingPathComponent("../../../..").standardizedFileURL
    static let folder = root.appendingPathComponent("data/ghost/ghost-1.7b-v3"), files = root.appendingPathComponent("data/ghost-model.tsv")
    static let reference = Result { try JSONDecoder().decode(Reference.self, from: Data(contentsOf: here.appendingPathComponent("reference.json"))) }
    nonisolated(unsafe) static let engine = Result {
        GhostEngine.useKernels(root.appendingPathComponent("build/mlx.metallib"))
        return try GhostEngine(folder: folder, files: files)
    }

    func testTokensAreTheReferenceTokens() throws {
        let t = try Tokenizer(json: Data(contentsOf: Self.folder.appendingPathComponent("tokenizer.json")))
        for r in try Self.reference.get().tokens {
            XCTAssertEqual(t.encode(r.text), r.ids, r.text)
            XCTAssertEqual(String(decoding: r.ids.flatMap(t.decode), as: UTF8.self), r.text.precomposedStringWithCanonicalMapping)
        }
        XCTAssertFalse(t.encode("<|endoftext|>").contains(t.end), "typed text is never a control token")
    }

    func testAnswersAreTheReferenceAnswers() throws {
        let e = try Self.engine.get()
        for warm in [false, true] {
            for r in try Self.reference.get().answers {
                if warm { _ = try e.complete(GhostWire.prompt(String(r.context.dropLast()), screen: r.screen), cancelled: { false }) } else { e.forget() }
                let got = try XCTUnwrap(e.complete(GhostWire.prompt(r.context, screen: r.screen), cancelled: { false }))
                XCTAssertEqual(got.text, r.text)
                if warm { XCTAssertGreaterThan(got.reused, 0) } else { XCTAssertEqual(got.reused, 0) }
            }
        }
    }

    func testCancellingLeavesACacheThatStillFits() throws {
        let e = try Self.engine.get(), r = try XCTUnwrap(Self.reference.get().answers.last { !$0.screen.isEmpty && $0.text.count > 3 })
        let prompt = GhostWire.prompt(r.context, screen: r.screen)
        for stop in 0..<4 {
            e.forget()
            var asked = 0
            XCTAssertNil(try e.complete(prompt, cancelled: { asked += 1; return asked > stop }))
            XCTAssertEqual(asked, stop + 1)
            XCTAssertEqual(try e.complete(prompt, cancelled: { false })?.text, r.text)
            XCTAssertEqual(try e.complete(prompt, cancelled: { false })?.text, r.text)
        }
        e.forget()
        XCTAssertTrue(e.holdsNothing)
    }

    func testWhereAnAnswerEnds() {
        func end(_ s: String) -> Int? { GhostEngine.end(of: Array(s.utf8)) }
        XCTAssertEqual(end("ab\nc"), 2); XCTAssertEqual(end("a</"), 1); XCTAssertNil(end("a<b/")); XCTAssertNil(end("a<")); XCTAssertNil(end(""))
    }

    func testMissingAndCutFilesAreToldApart() throws {
        let t = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: t, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: t) }
        func code() -> GhostCode? { do { _ = try GhostEngine(folder: t, files: Self.files); return nil } catch { return (error as? GhostEngine.Failure)?.code } }
        XCTAssertEqual(code(), .missing)
        for f in ["config.json", "tokenizer.json"] { try FileManager.default.copyItem(at: Self.folder.appendingPathComponent(f), to: t.appendingPathComponent(f)) }
        XCTAssertEqual(code(), .missing)
        try Data("x".utf8).write(to: t.appendingPathComponent("model.safetensors"))
        XCTAssertEqual(code(), .damaged)
        XCTAssertThrowsError(try GhostEngine(folder: Self.folder, files: t.appendingPathComponent("none"))) { XCTAssertEqual(($0 as? GhostEngine.Failure)?.code, .missing) }
    }
}
