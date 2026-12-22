/// Pure-Swift guards and state transitions for releasing hidden panel backing stores on idle or memory-pressure trim.
/// Kept free of AppKit so `ShanjieKitTests` can verify every boundary directly without creating windows.
public enum BorderlessPanelTrimGuard {
    /// Returns `true` only when a borderless panel is hidden, not animating, and larger than the collapsed `1×1` size.
    /// Never-shown `defer: true` panels (`0×0`), already-collapsed `1×1` panels, and visible or animating windows return `false`.
    public static func shouldCollapse(width: Double, height: Double, isVisible: Bool, animating: Bool) -> Bool {
        !isVisible && !animating && (width > 1 || height > 1)
    }
}

/// Lifecycle state for the lazy `.titled` English notice panel.
/// Tracks whether the window has been instantiated and whether it currently owns notice content so that:
/// - `isShown`, `hide`, and `trimIfHidden` never touch `window` before the first `show()`.
/// - Repeated `hide()` / `trimIfHidden()` calls after collapse are no-ops.
/// - Re-entrant `hide()` calls inside `windowWillClose(_:)` are ignored; deferred collapse runs at most once on the next turn
///   and leaves the window untouched if it was shown again in the meantime.
public struct TitledNoticeTrimState: Sendable {
    public private(set) var windowLoaded = false
    public private(set) var hasNoticeContent = false
    public private(set) var closing = false

    public init() {}

    public func isShown(windowVisible: () -> Bool) -> Bool {
        windowLoaded && windowVisible()
    }

    public mutating func markShown() {
        windowLoaded = true
        hasNoticeContent = true
    }

    public mutating func beginHide(windowVisible: () -> Bool) -> (shouldOrderOut: Bool, shouldCollapse: Bool) {
        guard windowLoaded, !closing else { return (false, false) }
        let shouldOrderOut = windowVisible()
        let shouldCollapse = hasNoticeContent
        hasNoticeContent = false
        return (shouldOrderOut, shouldCollapse)
    }

    public mutating func beginWillClose() {
        closing = true
    }

    public mutating func endWillClose() {
        closing = false
    }

    public mutating func takeDeferredCollapse(windowVisible: () -> Bool) -> Bool {
        guard windowLoaded, !closing, hasNoticeContent else { return false }
        guard !windowVisible() else { return false }
        hasNoticeContent = false
        return true
    }
}
