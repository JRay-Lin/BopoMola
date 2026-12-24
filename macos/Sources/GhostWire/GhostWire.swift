import Foundation

/// What the input method and 善解灰字.xpc (macos/GhostModel, which shares this folder by symlink) say to each other.
@objc public protocol GhostServing {
    /// Loads the model if it is not loaded. `code`: a `GhostCode`.
    func prepare(reply: @escaping @Sendable (_ code: Int) -> Void)
    /// `id` grows with every request; a newer one takes the place of an older one. `ms` and `reused` (tokens) are for the log.
    func complete(id: UInt64, prompt: String, reply: @escaping @Sendable (_ text: String, _ code: Int, _ ms: Int, _ reused: Int) -> Void)
    /// Drops the request `id` and any before it.
    func cancel(id: UInt64)
    /// Drops everything made from earlier prompts; the model stays.
    func forget()
    func status(reply: @escaping @Sendable (_ footprintMB: Int, _ loadMS: Int, _ warmMS: Int) -> Void)
}

public enum GhostCode: Int, Sendable {
    case ok = 0, superseded, missing, damaged, load, memory
}

public enum GhostWire {
    /// Info.plist of the input method: the service's bundle ID, written by scripts/spike-screen.sh.
    public static let serviceKey = "ShanjieGhostService"

    /// Character for character poc/ghost-llm/train/fmt.py. The training texts had no angle brackets in the screen part.
    public static func prompt(_ context: String, screen: String) -> String {
        let screen = screen.filter { $0 != "<" && $0 != ">" }
        return (screen.isEmpty ? "" : "<畫面>\n\(screen)\n</畫面>\n") + "<輸入>\(context)\n<續寫>"
    }
}
