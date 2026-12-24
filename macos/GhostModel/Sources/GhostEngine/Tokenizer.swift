import Foundation

/// The byte-level BPE of Qwen2/Qwen3 `tokenizer.json`: NFC, the split pattern of the file, then merges by rank. Special tokens written out
/// in the text are ordinary text here, so nothing typed or read from the screen can become a control token.
struct Tokenizer: Sendable {
    enum Failure: Error { case format }
    let end: Int
    private let bytes: [[UInt8]]
    private let byteID: [Int]
    private let merges: [UInt64: (rank: Int, id: Int)]
    private let split: NSRegularExpression

    init(json: Data) throws {
        guard let root = try JSONSerialization.jsonObject(with: json) as? [String: Any], let model = root["model"] as? [String: Any],
              let vocab = model["vocab"] as? [String: Int], let pairs = model["merges"] as? [[String]],
              let added = root["added_tokens"] as? [[String: Any]],
              let end = added.first(where: { $0["content"] as? String == "<|endoftext|>" })?["id"] as? Int,
              let pre = (root["pre_tokenizer"] as? [String: Any])?["pretokenizers"] as? [[String: Any]],
              let pattern = (pre.first?["pattern"] as? [String: Any])?["Regex"] as? String else { throw Failure.format }
        // GPT-2's printable stand-ins for the 256 bytes.
        var plain = [UInt8: UInt32](), next: UInt32 = 256
        for b in 0...255 {
            if (33...126).contains(b) || (161...172).contains(b) || (174...255).contains(b) { plain[UInt8(b)] = UInt32(b) } else { plain[UInt8(b)] = next; next += 1 }
        }
        let byte = Dictionary(uniqueKeysWithValues: plain.map { ($1, $0) })
        var table = [[UInt8]](repeating: [], count: (vocab.values.max() ?? 0) + 1)
        for (s, id) in vocab { table[id] = s.unicodeScalars.compactMap { byte[$0.value] } }
        var ids = [[UInt8]: Int](minimumCapacity: table.count)
        for (id, b) in table.enumerated() { ids[b] = id }
        var ranked = [UInt64: (rank: Int, id: Int)](minimumCapacity: pairs.count)
        for (rank, p) in pairs.enumerated() {
            guard p.count == 2, let a = vocab[p[0]], let b = vocab[p[1]], let to = ids[table[a] + table[b]] else { throw Failure.format }
            ranked[Self.key(a, b)] = (rank, to)
        }
        self.end = end
        bytes = table
        byteID = try (0...255).map { guard let id = ids[[UInt8($0)]] else { throw Failure.format }; return id }
        merges = ranked
        // ICU's \s lacks U+000B and U+0085, which the reference tokenizer counts as white space.
        split = try NSRegularExpression(pattern: pattern.replacingOccurrences(of: "\\s", with: "\\p{White_Space}").replacingOccurrences(of: "\\S", with: "\\P{White_Space}"))
    }

    private static func key(_ a: Int, _ b: Int) -> UInt64 { UInt64(a) << 32 | UInt64(b) }

    func encode(_ text: String) -> [Int] {
        let text = text.precomposedStringWithCanonicalMapping as NSString
        var out: [Int] = []
        split.enumerateMatches(in: text as String, range: NSRange(location: 0, length: text.length)) { m, _, _ in
            guard let m else { return }
            var ids = text.substring(with: m.range).utf8.map { byteID[Int($0)] }
            while ids.count > 1 {
                var best: (rank: Int, id: Int)?, at = 0
                for i in 0..<ids.count - 1 {
                    if let m = merges[Self.key(ids[i], ids[i + 1])], m.rank < best?.rank ?? .max { best = m; at = i }
                }
                guard let best else { break }
                ids[at] = best.id
                ids.remove(at: at + 1)
            }
            out += ids
        }
        return out
    }

    /// The bytes of a token; a character may be split over several tokens. Empty for special tokens.
    func decode(_ id: Int) -> [UInt8] { bytes.indices.contains(id) ? bytes[id] : [] }
}
