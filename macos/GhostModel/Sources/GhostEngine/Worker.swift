import Foundation
import GhostWire

/// What the engine does for the service; the tests put a stand-in here.
public protocol GhostWriting {
    func complete(_ prompt: String, cancelled: () -> Bool) throws -> (text: String, reused: Int)?
    func forget()
}
extension GhostEngine: GhostWriting {}

/// One question at a time on its own queue, and one waiting: the newest. Requests, cancels and timers never wait for the GPU.
public final class GhostWorker: @unchecked Sendable {
    public typealias Reply = @Sendable (_ text: String, _ code: GhostCode, _ ms: Int, _ reused: Int) -> Void
    private struct Job { let id: UInt64; let prompt: String; let at: DispatchTime; let reply: Reply }

    private let queue = DispatchQueue(label: "ghost", qos: .userInteractive)
    private let load: @Sendable () throws -> GhostWriting, quit: @Sendable () -> Void, lowMemory: @Sendable () -> Bool
    private let forgetAfter: Double, quitAfter: Double
    // On `queue`. `promptAt`: when the newest prompt the engine has seen arrived; nil when it holds none.
    private var engine: GhostWriting?, promptAt: DispatchTime?
    private let lock = NSLock()
    // Behind `lock`. `newest`: the only request that may still answer.
    private var waiting: Job?, newest: UInt64 = 0, lastUse = DispatchTime.now(), loadMS = 0, ending = false
    private let forgetTimer, quitTimer: DispatchSourceTimer

    public init(forgetAfter: Double = 3, quitAfter: Double = 1800, lowMemory: @escaping @Sendable () -> Bool = { false },
                quit: @escaping @Sendable () -> Void, load: @escaping @Sendable () throws -> GhostWriting) {
        (self.forgetAfter, self.quitAfter, self.lowMemory, self.quit, self.load) = (forgetAfter, quitAfter, lowMemory, quit, load)
        forgetTimer = DispatchSource.makeTimerSource(queue: queue)
        quitTimer = DispatchSource.makeTimerSource(queue: queue)
        forgetTimer.setEventHandler { [weak self] in self?.forgetOld(.now()) }
        // A request that arrives while the process ends breaks the connection; the input method asks once more.
        quitTimer.setEventHandler { [weak self] in if let self, self.lock.withLock({ self.waiting == nil && .now() >= self.lastUse + quitAfter }) { quit() } }
        used()
        forgetTimer.resume()
        quitTimer.resume()
    }

    public func prepare(_ reply: @escaping @Sendable (GhostCode) -> Void) {
        used()
        queue.async { reply(self.loaded().code) }
    }

    public func complete(id: UInt64, prompt: String, reply: @escaping Reply) {
        let dropped = lock.withLock {
            let old = waiting
            (waiting, newest) = (Job(id: id, prompt: prompt, at: .now(), reply: reply), id)
            return old
        }
        dropped?.reply("", .superseded, 0, 0)
        used()
        forgetTimer.schedule(deadline: .now() + forgetAfter)
        queue.async { self.work() }
    }

    public func cancel(id: UInt64) { drop { $0 <= id } }

    /// Also what is being computed now: it must not fill the cache again.
    public func forget() {
        drop { _ in true }
        queue.async { self.forgetOld(nil) }
    }

    public var loadTime: Int { lock.withLock { loadMS } }

    /// The system is short of memory: ends the service after the current question.
    public func give() {
        lock.withLock { ending = true }
        queue.async { self.quit() }
    }

    private func drop(_ which: (UInt64) -> Bool) {
        let dropped = lock.withLock { () -> Job? in
            guard which(newest) else { return nil }
            defer { waiting = nil }
            newest = 0
            return waiting
        }
        dropped?.reply("", .superseded, 0, 0)
    }

    private func used() {
        lock.withLock {
            lastUse = .now()
            quitTimer.schedule(deadline: lastUse + quitAfter, leeway: .seconds(1))
        }
    }
    /// Prompts older than the limit at `now`, or any when nil.
    private func forgetOld(_ now: DispatchTime?) {
        guard let at = promptAt, now.map({ $0 >= at + forgetAfter }) ?? true else { return }
        promptAt = nil
        engine?.forget()
    }

    private func loaded() -> (engine: GhostWriting?, code: GhostCode) {
        guard !lock.withLock({ ending }) else { return (nil, .memory) }
        if let engine { return (engine, .ok) }
        guard !lowMemory() else { return (nil, .memory) }
        let begin = ContinuousClock.now
        do {
            let new = try load()
            engine = new
            let ms = Int((ContinuousClock.now - begin) / .milliseconds(1))
            lock.withLock { loadMS = ms }
            return (new, .ok)
        } catch { return (nil, (error as? GhostEngine.Failure)?.code ?? .load) }
    }

    private func work() {
        guard let job = lock.withLock({ () -> Job? in defer { waiting = nil }; return waiting }) else { return }
        let (engine, code) = loaded()
        guard let engine else { return job.reply("", code, 0, 0) }
        // The timer may be waiting behind this very question.
        forgetOld(.now())
        promptAt = job.at
        let begin = ContinuousClock.now
        do {
            guard let r = try engine.complete(job.prompt, cancelled: { self.lock.withLock { self.newest != job.id } }) else { return job.reply("", .superseded, 0, 0) }
            job.reply(r.text, .ok, Int((ContinuousClock.now - begin) / .milliseconds(1)), r.reused)
        } catch {
            self.engine = nil
            job.reply("", .load, 0, 0)
        }
    }
}
