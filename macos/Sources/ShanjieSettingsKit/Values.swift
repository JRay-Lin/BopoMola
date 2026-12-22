import Foundation

// SETTINGS-PROC-1 §1.1: the setting values the input method and the settings program both use. The core's codes for them
// (`code`) stay in ShanjieKit as extensions; the settings program never links the core.

/// 空白鍵 (docs/spec/keys-and-composition.md §4.1.4): what a plain Space does on a composition. Stored by raw value.
public enum SpaceBehavior: String, Codable, CaseIterable, Sendable {
    /// The rules as they are (rule 15: Space opens the window).
    case original
    /// At the end of the composition, commit it and a space; elsewhere a space unit.
    case commit
    /// A space unit at the cursor; Down opens the window.
    case compose

    public init(stored: String?) { self = stored.flatMap(SpaceBehavior.init(rawValue:)) ?? .original }
}

/// 標點排列 (docs/spec/keys-and-composition.md §8.1): stored by raw value.
public enum PunctLayout: String, Codable, CaseIterable, Sendable {
    /// Apple Zhuyin's punctuation keys (the default).
    case apple
    /// McBopomofo's: ten cells differ.
    case mcbopomofo

    /// The stored preference: absent or unknown is `apple`.
    public init(stored: String?) { self = stored.flatMap(PunctLayout.init(rawValue:)) ?? .apple }
}

/// 語意校正的強度 (docs/spec/semantic-rerank.md §8.2): stored by raw value.
public enum RerankLevel: String, Codable, CaseIterable, Sendable {
    case conservative
    case standard
    case aggressive
}

/// How the chat or formal profile is chosen (docs/spec/macos-shell.md §5.1): by the app (`chatApps` and the
/// user's per-app choices), or always one of the two.
public enum ProfileMode: String, Codable, CaseIterable, Sendable {
    case auto
    case chat
    case formal
}

/// Which Shift key's lone tap switches (docs/spec/keys-and-composition.md §9.1, the 用哪一側的 Shift choice); the raw value is
/// the stored preference.
public enum ShiftSide: String, Codable, CaseIterable, Sendable {
    case both, right, left

    /// The stored preference: absent or unknown is `both`.
    public init(stored: String?) { self = stored.flatMap(ShiftSide.init(rawValue:)) ?? .both }
}

/// The last update check's outcome (docs/spec/install-and-update.md §3.4–§3.6).
public enum UpdateResult: String, Codable, Equatable, Sendable {
    case upToDate, available, failed
}
