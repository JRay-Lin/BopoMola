import Foundation
import GhostWire
import ShanjieKit

/// SPIKE ghost text: `shanjie --ghost-check` answers questions from standard input the way typing does (EmbeddedCompleter, the XPC
/// service, the clean-up), from inside the signed and sandboxed app. No input method server, no fallback. One JSON object per line:
/// `{"ctx": …, "screen": …}` in, `{"text": …, "clean": …, "ms": …}` out; `text` is null when there was no answer in time.
@MainActor
enum GhostCheck {
    private struct Question: Decodable { let ctx: String; let screen: String }

    private static var ready = false

    static func run() -> Never {
        guard let service = GhostService() else {
            FileHandle.standardError.write(Data("ghost-check: this build has no ghost text model (scripts/spike-screen.sh build)\n".utf8))
            exit(1)
        }
        let completer = EmbeddedCompleter(link: service, fallback: nil)
        completer.log = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
        let begin = ContinuousClock.now
        service.prepare { answer in
            if answer == .broken { exit(1) }
            if case .failed(let code) = answer { say(["failed": code.rawValue]) }
            ready = true
            let ms = (ContinuousClock.now - begin) / .milliseconds(1)
            status(service) { say(["ready": ms].merging($0) { a, _ in a }); next(completer, service) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { MainActor.assumeIsolated { if !ready { exit(1) } } }
        dispatchMain()
    }

    private static func next(_ completer: EmbeddedCompleter, _ service: GhostService) {
        DispatchQueue.global().async {
            let line = readLine()
            Task { @MainActor in
                guard let line else { return status(service) { say($0); exit(0) } }
                guard let q = try? JSONDecoder().decode(Question.self, from: Data(line.utf8)) else { exit(64) }
                let begin = ContinuousClock.now
                completer.complete(q.ctx, screen: q.screen) { raw in
                    let ms = (ContinuousClock.now - begin) / .milliseconds(1)
                    say(["text": raw ?? NSNull(), "clean": GhostSpike.clean(raw ?? "", context: q.ctx), "ms": ms])
                    next(completer, service)
                }
            }
        }
    }

    private static func status(_ service: GhostService, _ done: @escaping @MainActor ([String: Any]) -> Void) {
        service.status { s in done(s.map { ["footprintMB": $0.footprintMB, "loadMS": $0.loadMS, "warmMS": $0.warmMS] } ?? ["ended": true]) }
    }

    private static func say(_ o: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: o, options: .sortedKeys) else { return }
        FileHandle.standardOutput.write(d + Data("\n".utf8))
    }
}
