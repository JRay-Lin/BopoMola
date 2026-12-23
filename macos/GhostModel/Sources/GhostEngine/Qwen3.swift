import Foundation
import MLX

/// Qwen3 (tied embeddings) from an MLX affine-quantized folder, with one KV cache that is cut back to the part of the next prompt that
/// did not change. Not thread safe.
final class Qwen3 {
    struct Config: Decodable {
        struct Quantization: Decodable { let group_size: Int; let bits: Int }
        let model_type: String, tie_word_embeddings: Bool, quantization: Quantization
        let hidden_size: Int, num_hidden_layers: Int, num_attention_heads: Int, num_key_value_heads: Int, head_dim: Int
        let rms_norm_eps: Float, rope_theta: Float
    }
    enum Failure: Error { case unsupported, missing(String) }

    private struct Quantized { let w: MLXArray, scales: MLXArray, biases: MLXArray }
    private struct Layer { let q, k, v, o, gate, up, down: Quantized; let qNorm, kNorm, before, after: MLXArray }
    private let c: Config
    private let embed: Quantized, norm: MLXArray, layers: [Layer]
    private var keys: [MLXArray?], values: [MLXArray?]
    private(set) var offset = 0

    init(config: Config, weights: [String: MLXArray]) throws {
        guard config.model_type == "qwen3", config.tie_word_embeddings else { throw Failure.unsupported }
        func get(_ n: String) throws -> MLXArray { guard let a = weights[n] else { throw Failure.missing(n) }; return a }
        func quantized(_ n: String) throws -> Quantized { try Quantized(w: get(n + ".weight"), scales: get(n + ".scales"), biases: get(n + ".biases")) }
        c = config
        embed = try quantized("model.embed_tokens")
        norm = try get("model.norm.weight")
        layers = try (0..<config.num_hidden_layers).map { i in
            let p = "model.layers.\(i)."
            return try Layer(q: quantized(p + "self_attn.q_proj"), k: quantized(p + "self_attn.k_proj"), v: quantized(p + "self_attn.v_proj"), o: quantized(p + "self_attn.o_proj"),
                             gate: quantized(p + "mlp.gate_proj"), up: quantized(p + "mlp.up_proj"), down: quantized(p + "mlp.down_proj"),
                             qNorm: get(p + "self_attn.q_norm.weight"), kNorm: get(p + "self_attn.k_norm.weight"),
                             before: get(p + "input_layernorm.weight"), after: get(p + "post_attention_layernorm.weight"))
        }
        keys = Array(repeating: nil, count: config.num_hidden_layers)
        values = keys
    }

    /// Forgets everything after the first `count` tokens; at 0 the arrays go too.
    func cut(to count: Int) {
        offset = min(offset, count)
        if offset == 0 { keys = keys.map { _ in nil }; values = keys }
    }
    var holdsNothing: Bool { offset == 0 && (keys + values).allSatisfy { $0 == nil } }

    /// Runs `tokens` after what the cache holds; the most likely next token, not evaluated yet.
    func next(_ tokens: MLXArray) -> MLXArray {
        let n = tokens.dim(0), t = tokens.reshaped(1, n)
        var h = dequantized(embed.w[t], scales: embed.scales[t], biases: embed.biases[t], groupSize: c.quantization.group_size, bits: c.quantization.bits)
        for (i, l) in layers.enumerated() {
            h = h + attention(l, i, MLXFast.rmsNorm(h, weight: l.before, eps: c.rms_norm_eps), n)
            let x = MLXFast.rmsNorm(h, weight: l.after, eps: c.rms_norm_eps)
            h = h + mul(silu(mul(x, l.gate)) * mul(x, l.up), l.down)
        }
        offset += n
        let last = MLXFast.rmsNorm(h[0..., (n - 1)..., 0...], weight: norm, eps: c.rms_norm_eps)
        return argMax(mul(last, embed), axis: -1).reshaped(1)
    }

    private func silu(_ x: MLXArray) -> MLXArray { x * sigmoid(x) }
    private func mul(_ x: MLXArray, _ q: Quantized) -> MLXArray {
        quantizedMM(x, q.w, scales: q.scales, biases: q.biases, transpose: true, groupSize: c.quantization.group_size, bits: c.quantization.bits)
    }

    private func attention(_ l: Layer, _ i: Int, _ x: MLXArray, _ n: Int) -> MLXArray {
        func heads(_ a: MLXArray, _ count: Int) -> MLXArray { a.reshaped(1, n, count, c.head_dim) }
        func rope(_ a: MLXArray) -> MLXArray { MLXFast.RoPE(a, dimensions: c.head_dim, traditional: false, base: c.rope_theta, scale: 1, offset: offset) }
        let q = rope(MLXFast.rmsNorm(heads(mul(x, l.q), c.num_attention_heads), weight: l.qNorm, eps: c.rms_norm_eps).transposed(0, 2, 1, 3))
        let k = rope(MLXFast.rmsNorm(heads(mul(x, l.k), c.num_key_value_heads), weight: l.kNorm, eps: c.rms_norm_eps).transposed(0, 2, 1, 3))
        let v = heads(mul(x, l.v), c.num_key_value_heads).transposed(0, 2, 1, 3)
        let all = (store(&keys[i], k, n), store(&values[i], v, n))
        let a = MLXFast.scaledDotProductAttention(queries: q, keys: all.0, values: all.1, scale: 1 / Float(c.head_dim).squareRoot(), mask: n > 1 ? .causal : .none)
        return mul(a.transposed(0, 2, 1, 3).reshaped(1, n, -1), l.o)
    }

    private func store(_ slot: inout MLXArray?, _ x: MLXArray, _ n: Int) -> MLXArray {
        let room = (offset + n + 255) / 256 * 256
        if slot == nil || slot!.dim(2) < offset + n {
            let more = MLXArray.zeros([1, x.dim(1), room - (slot?.dim(2) ?? 0), x.dim(3)], dtype: x.dtype)
            slot = slot.map { concatenated([$0, more], axis: 2) } ?? more
        }
        slot![0..., 0..., offset..<(offset + n), 0...] = x
        return slot![0..., 0..., 0..<(offset + n), 0...]
    }
}
