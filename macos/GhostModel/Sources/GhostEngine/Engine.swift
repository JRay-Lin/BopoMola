import Foundation
import GhostWire
import MLX

/// The ghost text model: greedy, at most 12 tokens, up to a line break, `</` or the end token (poc/ghost-llm/train/evalm.py). Keeps the
/// KV cache of the last prompt, so the next one costs only what changed. One thread at a time.
public final class GhostEngine {
    public struct Failure: Error { public let code: GhostCode }
    static let longest = 12

    private let model: Qwen3, tokenizer: Tokenizer
    /// The tokens the cache stands for.
    private var held: [Int] = []

    /// `files`: name, bytes and SHA-256 per line (data/ghost-model.tsv). The hashes are checked when the app is built and the signature
    /// covers the result; here only that every file is there in full.
    public init(folder: URL, files: URL) throws {
        guard let list = try? String(contentsOf: files, encoding: .utf8) else { throw Failure(code: .missing) }
        for line in list.split(separator: "\n") {
            let f = line.split(separator: "\t")
            guard f.count == 3, let size = try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(String(f[0])).path)[.size] as? Int else { throw Failure(code: .missing) }
            guard size == Int(f[1]) else { throw Failure(code: .damaged) }
        }
        Memory.cacheLimit = 32 << 20
        do {
            tokenizer = try Tokenizer(json: Data(contentsOf: folder.appendingPathComponent("tokenizer.json")))
            let config = try JSONDecoder().decode(Qwen3.Config.self, from: Data(contentsOf: folder.appendingPathComponent("config.json")))
            model = try withError {
                let weights = try loadArrays(url: folder.appendingPathComponent("model.safetensors"))
                eval(Array(weights.values))
                return try Qwen3(config: config, weights: weights)
            }
        } catch { throw Failure(code: .load) }
    }

    /// Compiles the shaders both a long and a short prompt need.
    public func warm() throws {
        _ = try complete(GhostWire.prompt("今天", screen: String(repeating: "天氣很好\n", count: 40)), cancelled: { false })
        _ = try complete(GhostWire.prompt("今天的", screen: ""), cancelled: { false })
        forget()
    }

    /// Drops the tokens and the arrays made from earlier prompts.
    public func forget() {
        held = []
        model.cut(to: 0)
        Memory.clearCache()
    }
    var holdsNothing: Bool { held.isEmpty && model.holdsNothing }

    /// nil when `cancelled` says so, asked before the prompt and before every token.
    public func complete(_ prompt: String, cancelled: () -> Bool) throws -> (text: String, reused: Int)? {
        let ids = tokenizer.encode(prompt)
        guard !ids.isEmpty, !cancelled() else { return nil }
        let reused = min(zip(ids, held).prefix { $0 == $1 }.count, ids.count - 1)
        do {
            return try withError { error in
                model.cut(to: reused)
                held = ids
                var next = model.next(MLXArray(ids[reused...].map(Int32.init)))
                asyncEval(next)
                var out: [UInt8] = []
                for n in 1...Self.longest {
                    // The step after this one starts before this token is read, or the GPU would wait for the CPU.
                    let following = n < Self.longest ? model.next(next) : nil
                    if let following { asyncEval(following) }
                    let id = Int(next.item(Int32.self))
                    try error.check()
                    if cancelled() { model.cut(to: held.count); return nil }
                    if id == tokenizer.end { break }
                    held.append(id)
                    out += tokenizer.decode(id)
                    if let end = Self.end(of: out) { out.removeSubrange(end...); break }
                    if let following { next = following }
                }
                // The last token read was never fed when the length ended it; the one after it was when something else did.
                held = Array(held.prefix(model.offset))
                model.cut(to: held.count)
                var text = String(decoding: out, as: UTF8.self)
                while text.last == "\u{FFFD}" { text.removeLast() }  // half a character at the length limit
                return (text, reused)
            }
        } catch {
            forget()
            throw Failure(code: .load)
        }
    }

    static func end(of bytes: [UInt8]) -> Int? {
        bytes.indices.first { bytes[$0] == 10 || (bytes[$0] == 60 && $0 + 1 < bytes.count && bytes[$0 + 1] == 47) }
    }

    public static var footprintMB: Int {
        var info = task_vm_info_data_t(), n = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(n)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &n) } }
        return Int(info.phys_footprint >> 20)
    }
    /// The kernels compiled when the app was built (scripts/spike-screen.sh); `swift build` cannot make them.
    public static func useKernels(_ url: URL) { GPU.metallib = url }
}
