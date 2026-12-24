import Foundation

/// SPIKE screen context (throwaway): what the input method asks 善解讀畫面.app, the helper outside the sandbox. Both ends check the
/// other's signature (`requirementKey` in each Info.plist, written when they are signed together).
@objc public protocol ScreenReading {
    /// The text around `caret` (Cocoa screen coordinates) in the focused window of `pid`: a `ScreenText` as JSON, empty when there is none.
    func read(pid: Int32, caret: CGRect, reply: @escaping @Sendable (_ text: Data, _ ms: Int) -> Void)
    /// A `FieldKind`: the focused element of `pid`.
    func field(pid: Int32, reply: @escaping @Sendable (_ kind: Int) -> Void)
    func permissions(reply: @escaping @Sendable (_ accessibility: Bool, _ screen: Bool) -> Void)
    /// `action`: a `ScreenAction`.
    func perform(_ action: String)
}

/// The field typed into, in an app that has ordinary ones and terminals under one bundle ID. Only `text` is treated as an ordinary field.
public enum FieldKind: Int, Sendable {
    case unknown, text, terminal

    /// Orca, an Electron app: chat boxes and xterm.js.
    public static let apps: Set<String> = ["com.stablyai.orca"]

    /// From the accessibility attributes of the focused element. `classes`: its DOM classes, nil when they could not be read. The chat box is a
    /// ProseMirror editor. xterm.js types into a hidden `xterm-helper-textarea`, and Orca has other hidden fields that pass keys on (remote
    /// browser, emulator), so what is not known to be an editor stays unknown.
    public static func of(role: String?, subrole: String?, classes: [String]?) -> FieldKind {
        guard role == "AXTextArea" || role == "AXTextField", subrole != "AXSecureTextField", let classes else { return .unknown }
        if classes.contains(where: { $0.hasPrefix("xterm") }) { return .terminal }
        return classes.contains("ProseMirror") ? .text : .unknown
    }
}

/// The settings window's buttons for 善解讀畫面.app. The first two make the system ask and open its page of System Settings.
public enum ScreenAction: String, CaseIterable, Sendable {
    case accessibility, screen
    /// For adding it to a list by hand.
    case reveal
}

public enum ScreenWire {
    public static let serviceKey = "ShanjieScreenService"
    public static let requirementKey = "ShanjieScreenPeer"
}

/// The texts near the caret, kept in memory only. What the model gets is chosen per question: `about`.
public struct ScreenText: Codable, Equatable, Sendable {
    public struct Piece: Codable, Equatable, Sendable {
        public let text: String
        /// Top-left origin, in points.
        public let frame: CGRect
        public init(text: String, frame: CGRect) { self.text = text; self.frame = frame }
    }

    /// More makes the model slower, about 0.3 s for 400 characters.
    static let limit = 200
    static let maxRead = 2500
    let caret: CGRect
    /// Nearest first.
    let pieces: [Piece]
    public var count: Int { pieces.reduce(0) { $0 + $1.text.count } }

    /// Sentence by sentence, without the caret's own line, which is the text being typed.
    public init(_ found: [Piece], caret: CGRect) {
        self.caret = caret
        var parts: [Piece] = []
        for p in found {
            let lines = p.text.replacingOccurrences(of: "([。！？!?])", with: "$1\n", options: .regularExpression).split(whereSeparator: \.isNewline)
            let h = p.frame.height / CGFloat(max(lines.count, 1))
            for (i, l) in lines.enumerated() {
                // Long runs of letters and digits are keys, tokens and paths.
                let t = l.split(whereSeparator: \.isWhitespace).filter { w in w.utf8.count < 20 || !w.utf8.allSatisfy { $0 < 128 } }.joined(separator: " ")
                let f = CGRect(x: p.frame.minX, y: p.frame.minY + CGFloat(i) * h, width: p.frame.width, height: h)
                if t.count >= 2, !(f.midY > caret.minY && f.midY < caret.maxY) { parts.append(Piece(text: t, frame: f)) }
            }
        }
        var left = Self.maxRead, kept: [Piece] = []
        for (_, p) in parts.map({ (Self.gap($0.frame, caret), $0) }).sorted(by: { $0.0 < $1.0 }) where left > 0 {
            kept.append(Piece(text: String(p.text.prefix(left)), frame: p.frame)); left -= p.text.count
        }
        pieces = kept
    }

    private static func gap(_ f: CGRect, _ caret: CGRect) -> CGFloat {
        max(caret.minY - f.maxY, f.minY - caret.maxY, 0) + max(caret.minX - f.maxX, f.minX - caret.maxX, 0) / 2
    }

    private static func pairs(_ s: String) -> Set<String> {
        let c = Array(s.lowercased().filter { $0.isLetter || $0.isNumber })
        return c.count < 2 ? [] : Set((0..<c.count - 1).map { String(c[$0...$0 + 1]) })
    }

    /// The pieces that share words with `context`, rare words counting more, and the nearest ones; in reading order, one per line.
    public func about(_ context: String) -> String {
        let typed = Self.pairs(context), want = Self.pairs(String(context.suffix(24)))
        var all: [Piece] = [], sets: [Set<String>] = [], seen: Set<String> = []
        for p in pieces where seen.insert(p.text).inserted {
            let s = Self.pairs(p.text)
            // An earlier line of the same draft says nothing new.
            if s.count >= 5, s.intersection(typed).count * 5 >= s.count * 4 { continue }
            all.append(p); sets.append(s)
        }
        var known: [String: Int] = [:]
        for s in sets { for g in s { known[g, default: 0] += 1 } }
        let shared = sets.map { s in want.intersection(s).reduce(0.0) { $0 + log(Double(all.count + 1) / Double(known[$1] ?? 1)) } }
        let score = all.indices.map { i in
            let f = all[i].frame
            // The rest of a wrapped sentence, or the name above a message.
            let beside = all.indices.filter { $0 != i && abs(all[$0].frame.midY - f.midY) < 2 * max(f.height, 14) && abs(all[$0].frame.minX - f.minX) < 30 }.map { shared[$0] }.max() ?? 0
            let button = all[i].text.count <= 4 && beside == 0
            return (shared[i] + 0.3 * beside + 4 * exp(-Double(Self.gap(f, caret)) / 80)) * (button ? 0.3 : 1)
        }
        var left = Self.limit, kept: [Piece] = []
        for i in all.indices.sorted(by: { (score[$0], $1) > (score[$1], $0) }) where left > 0 {
            kept.append(Piece(text: String(all[i].text.prefix(left)), frame: all[i].frame)); left -= all[i].text.count
        }
        return kept.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }.map(\.text).joined(separator: "\n")
    }
}
