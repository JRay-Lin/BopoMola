import Foundation

/// One sent composition for training the ghost text model (docs/superpowers/specs/2026-12-24-ghost-typing-log-design.md). Holds typed
/// text: never an Error, never printed, and it leaves this file only through `TypingLogSink`.
public struct TypingRecord: Codable, Equatable, Sendable {
    public struct Ask: Codable, Equatable, Sendable {
        /// How much of `text` was typed when the model was asked, in Unicode scalars.
        public var at: Int
        /// Index into `screens`.
        public var scr: Int?
        /// The model's text as it was last drawn at this point: its answer, or what was left of the one before.
        public var ghost: String?
        public var tab: Bool?
    }
    public var v = 1
    /// Unix seconds.
    public var t: Int
    /// This run of the input method, and the field within it: only records that share both may continue each other.
    public var run: String
    public var s: Int
    public var left: String
    public var text: String
    public var screens: [String]
    public var asks: [Ask]
}

/// Where the records go (`TypingLogFiles`; tests: memory). Every call returns at once.
public protocol TypingLogSink: AnyObject, Sendable {
    func append(_ record: TypingRecord)
    func clear(_ done: @escaping @MainActor @Sendable () -> Void)
    /// `on` is the caller's.
    var status: TypingLogStatus { get }
}

/// SPIKE ghost text: what is typed, for training the model on this Mac. Only a build of scripts/spike-screen.sh has one; `Shell.typingLog`
/// is nil everywhere else. Collects one composition and hands it over when it is sent. The gate of docs/spec/privacy.md §5.1 drops
/// what was collected (`Session.applyLearningGate`), and is looked at once more before the hand-over.
@MainActor
public final class TypingLog {
    static let maxAsks = 64, maxScreens = 8, longestRun = 20

    private struct Draft {
        var left: String
        var screens: [String] = []
        /// `typed`: the composition when the model was asked.
        var asks: [(typed: String, ask: TypingRecord.Ask)] = []
    }

    private let sink: TypingLogSink, save: @MainActor (Bool) -> Void, now: @MainActor () -> Date
    private let run = String(UInt32.random(in: .min ... .max), radix: 16)
    private var field = 0
    private var draft: Draft?
    public private(set) var enabled: Bool

    public init(sink: TypingLogSink, enabled: Bool, save: @escaping @MainActor (Bool) -> Void, now: @escaping @MainActor () -> Date = { Date() }) {
        (self.sink, self.enabled, self.save, self.now) = (sink, enabled, save, now)
    }

    public var status: TypingLogStatus {
        var s = sink.status
        s.on = enabled
        return s
    }

    public func setEnabled(_ on: Bool) {
        enabled = on
        draft = nil
        save(on)
    }

    public func clear(_ done: @escaping @MainActor @Sendable () -> Void) {
        draft = nil
        sink.clear(done)
    }

    /// Another field, app or activation: what follows does not continue what came before.
    func newField() { field += 1; draft = nil }

    func begin(left: String) { if enabled { draft = Draft(left: left) } }
    /// The model will be given `left` instead; it was not asked yet.
    func replace(left: String) { draft?.left = left }
    func drop() { draft = nil }

    /// The model is asked with `typed` in the composition.
    func ask(typed: String, screen: String) {
        guard var d = draft else { return }
        // The same question again because the screen's text came: one entry, which keeps what was drawn.
        var drawn: String?
        if let last = d.asks.last, last.typed == typed, last.ask.tab == nil { drawn = d.asks.removeLast().ask.ghost }
        guard d.asks.count < Self.maxAsks else { return }
        var scr: Int?
        if !screen.isEmpty {
            scr = d.screens.firstIndex(of: screen)
            if scr == nil, d.screens.count < Self.maxScreens { d.screens.append(screen); scr = d.screens.count - 1 }
        }
        d.asks.append((typed, .init(at: typed.unicodeScalars.count, scr: scr, ghost: drawn)))
        draft = d
    }

    func shown(_ ghost: String, typed: String) { change(typed) { $0.ghost = ghost } }
    func accepted(typed: String) { change(typed) { $0.tab = true } }

    private func change(_ typed: String, _ f: (inout TypingRecord.Ask) -> Void) {
        guard let n = draft?.asks.count, n > 0, draft!.asks[n - 1].typed == typed else { return }
        f(&draft!.asks[n - 1].ask)
    }

    /// `text` was sent and `rest` stays in the composition. `allowed`: the gate, looked at just now.
    func sent(_ text: String, rest: String, allowed: Bool) {
        guard let d = draft else { return }
        draft = nil
        guard enabled, allowed else { return }
        // Characters changed after the question: what followed it cannot be told.
        let kept = d.asks.filter { (text + rest).hasPrefix($0.typed) }
        if !rest.isEmpty {
            // The questions about what stays go on with it.
            var next = Draft(left: String((d.left + text).suffix(LeftContext.maxGraphemes)), screens: d.screens)
            next.asks = kept.filter { $0.typed.count > text.count }.map { typed, ask in
                var a = ask
                a.at -= text.unicodeScalars.count
                return (String(typed.dropFirst(text.count)), a)
            }
            draft = next
        }
        guard text.contains(where: CJKSpacing.isHan), Self.afterLongRun(text) == nil else { return }
        var asks = kept.filter { $0.typed.count <= text.count }.map(\.ask)
        let used = Set(asks.compactMap(\.scr)).sorted()
        for i in asks.indices { asks[i].scr = asks[i].scr.flatMap(used.firstIndex) }
        sink.append(TypingRecord(t: Int(now().timeIntervalSince1970), run: run, s: field, left: Self.afterLongRun(d.left) ?? d.left, text: text,
                                 screens: used.map { d.screens[$0] }, asks: asks))
    }

    /// What follows the last long run of ASCII without a space (a key, a token, an address), nil when there is none.
    static func afterLongRun(_ s: String) -> String? {
        var run = 0, end: String.Index?
        for i in s.unicodeScalars.indices {
            let c = s.unicodeScalars[i]
            run = c.value > 0x20 && c.value < 0x7F ? run + 1 : 0
            if run >= longestRun { end = s.unicodeScalars.index(after: i) }
        }
        return end.map { String(s.unicodeScalars[$0...]) }
    }
}
