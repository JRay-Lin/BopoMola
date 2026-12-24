import Foundation
import GhostWire

public enum GhostAnswer: Equatable, Sendable {
    /// `reused`: tokens the service did not have to compute again.
    case text(String, ms: Int, reused: Int)
    case failed(GhostCode)
    /// The connection broke before the answer.
    case broken
}

/// The way to 善解灰字.xpc. Every call answers once at most.
@MainActor
public protocol GhostLink: AnyObject {
    /// `.text("")` when the model is loaded.
    func prepare(_ done: @escaping @MainActor (GhostAnswer) -> Void)
    func complete(id: UInt64, prompt: String, done: @escaping @MainActor (GhostAnswer) -> Void)
    func cancel(id: UInt64)
    func forget()
    /// The service ended, whether or not something was asked.
    var onInterruption: (@MainActor @Sendable () -> Void)? { get set }
}

/// SPIKE ghost text: the model that ships with the input method, in its own process. Only the newest request answers, within a second.
/// When the service cannot answer, `fallback` does, for a minute at first and twice as long after each further failure.
@MainActor
public final class EmbeddedCompleter: GhostCompleter {
    public typealias After = @MainActor (Duration, @escaping @MainActor () -> Void) -> Void
    static let timeout = Duration.seconds(1), loadTimeout = Duration.seconds(30), pause = Duration.seconds(60), longestPause = Duration.seconds(3600)
    static let timeoutsAllowed = 2

    private struct Request { let id: UInt64; let context: String; let screen: String; let deadline: ContinuousClock.Instant; let done: @MainActor (String?) -> Void }
    private let link: GhostLink, fallback: GhostCompleter?, now: @MainActor () -> ContinuousClock.Instant, after: After
    /// Numbers and codes only.
    public var log: @MainActor (String) -> Void = { _ in }
    /// `sent`: the request the service still owes an answer; nil once it answered, timed out or the fallback has it.
    private var id: UInt64 = 0, current: Request?, sent: UInt64?
    /// Whether the user may still be asked about (docs/spec/privacy.md §5.1), looked at before every sending.
    public var mayAsk: @MainActor () -> Bool = { true }
    /// `asked`: the service has seen a prompt since it was last told to forget.
    private var asked = false
    /// The request that was sent a second time.
    private var resent: UInt64?
    private var ready = false, preparing: UInt64?, prepares: UInt64 = 0
    private var timeouts = 0, breaks = 0, failures = 0, pausedUntil: ContinuousClock.Instant?

    public init(link: GhostLink, fallback: GhostCompleter?, now: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
                after: @escaping After = { d, run in Task { @MainActor in try? await Task.sleep(for: d); run() } }) {
        (self.link, self.fallback, self.now, self.after) = (link, fallback, now, after)
        link.onInterruption = { [weak self] in
            self?.ready = false
            self?.asked = false
        }
    }

    private var paused: Bool { pausedUntil.map { now() < $0 } ?? false }

    /// Also tells the service that it is still in use.
    public func prepare() {
        guard !paused else { fallback?.prepare(); return }
        guard preparing == nil else { return }
        prepares += 1
        let mine = prepares
        preparing = mine
        after(Self.loadTimeout) { [weak self] in
            guard let self, self.preparing == mine else { return }
            self.preparing = nil
            self.fail("load timeout")
        }
        link.prepare { [weak self] answer in
            guard let self, self.preparing == mine else { return }
            self.preparing = nil
            switch answer {
            case .text: self.ready = true
            case .failed(let code): self.fail("code \(code.rawValue)")
            // A waiting request hears of the same break itself.
            case .broken: self.ready = false; if self.current == nil { self.broke() }
            }
        }
    }

    public func complete(_ context: String, screen: String, done: @escaping @MainActor (String?) -> Void) {
        fallback?.cancel()
        id += 1
        let mine = id
        (current, sent) = (Request(id: mine, context: context, screen: screen, deadline: now() + Self.timeout, done: done), nil)
        if paused { useFallback() } else { send() }
        after(Self.timeout) { [weak self] in if self?.current?.id == mine { self?.expire() } }
    }

    /// One second for the whole way, the second try and the fallback included: until then the shell eats Tab.
    private func expire() {
        guard let request = current else { return }
        let own = sent == request.id
        if own { link.cancel(id: request.id) } else { fallback?.cancel() }
        log("timeout own=\(own) loaded=\(ready)")
        finish(nil)
        guard own, ready else { return }
        timeouts += 1
        if timeouts > Self.timeoutsAllowed { fail("timeouts") }
    }

    public func cancel() {
        fallback?.cancel()
        if let sent { link.cancel(id: sent) }
        (current, sent) = (nil, nil)
    }

    public func forget() {
        cancel()
        fallback?.forget()
        // Not by `ready`: an answer may be on its way.
        if asked { link.forget() }
        asked = false
    }

    private func send() {
        guard let request = current else { return }
        guard mayAsk() else { return finishLater() }
        let begin = now(), mine = request.id, screen = request.screen.count
        (sent, asked) = (mine, true)
        link.complete(id: mine, prompt: GhostWire.prompt(request.context, screen: request.screen)) { [weak self] answer in
            guard let self, self.sent == mine, let request = self.current else { return }
            if case .text = answer { self.ready = true }
            guard self.now() < request.deadline else { return self.expire() }
            switch answer {
            case .text(let text, let ms, let reused):
                (self.timeouts, self.breaks, self.failures) = (0, 0, 0)
                self.log("ms=\(ms) total=\(Int((self.now() - begin) / .milliseconds(1))) chars=\(text.count) screen=\(screen) reused=\(reused)")
                self.finish(text)
            case .failed(.superseded): self.finish(nil)
            case .failed(let code): self.fail("code \(code.rawValue)")
            case .broken:
                self.ready = false
                // It may have ended for idleness just then.
                if !self.broke(request: mine) { self.send() }
            }
        }
    }

    /// No answer, but never inside `complete`: the shell is still drawing.
    private func finishLater() {
        let mine = current?.id
        sent = nil
        Task { @MainActor [weak self] in if self?.current?.id == mine { self?.finish(nil) } }
    }

    private func finish(_ text: String?) {
        let done = current?.done
        (current, sent) = (nil, nil)
        done?(text)
    }

    /// Whether that was one break too many: the second for the same request, or the third without any answer between (the service
    /// may die each time before a request lives long enough to be sent twice).
    @discardableResult
    private func broke(request: UInt64? = nil) -> Bool {
        breaks += 1
        defer { resent = request }
        guard breaks > 2 || (request != nil && resent == request) else { return false }
        fail("broken")
        return true
    }

    private func fail(_ why: String) {
        let pause = min(Self.pause * (1 << min(failures, 6)), Self.longestPause)
        failures += 1
        (ready, timeouts, breaks, preparing, sent) = (false, 0, 0, nil, nil)
        pausedUntil = now() + pause
        log("off \(why) for=\(pause.components.seconds)s")
        fallback?.prepare()
        guard current != nil else { return }
        if fallback == nil { finish(nil) } else { useFallback() }
    }

    private func useFallback() {
        guard let request = current else { return }
        let mine = request.id
        guard let fallback, mayAsk() else { return finishLater() }
        fallback.complete(request.context, screen: request.screen) { [weak self] text in
            guard let self, let request = self.current, request.id == mine else { return }
            if self.now() < request.deadline { self.finish(text) } else { self.expire() }
        }
    }
}
