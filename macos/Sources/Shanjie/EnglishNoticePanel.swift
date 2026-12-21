import AppKit
import ShanjieKit

/// The explanation window of the English defaults change (docs/spec/english-mixed.md §10.3): a small panel of the
/// input method's own, nonactivating and never key like `PanelWindow`, so the typing app keeps the keyboard focus, while its
/// buttons and close button still take clicks. It places itself with `PanelPlacement.noticeOrigin`, away from the caret. System
/// controls and the system's default window animation. AppKit only: the input method loads no SwiftUI (SETTINGS-PROC-1).
@MainActor
final class EnglishNoticeAdapter: NSObject, EnglishNoticePanel, NSWindowDelegate {
    /// The text column's width; a round first value for the device rounds, not measured.
    private static let width: CGFloat = 400
    private lazy var window: PanelWindow = {
        let w = PanelWindow(contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        w.title = "善解"
        w.level = .floating
        w.hidesOnDeactivate = false
        w.isReleasedWhenClosed = false
        w.delegate = self
        return w
    }()
    private var done: (@MainActor (Bool) -> Void)?
    private var trimState = TitledNoticeTrimState()

    var isShown: Bool { trimState.isShown { window.isVisible } }

    func show(caret: NSRect?, done: @escaping @MainActor (Bool) -> Void) {
        self.done = done
        let content = noticeView()
        window.contentView = content
        trimState.markShown()
        window.setContentSize(content.fittingSize)
        let screens = NSScreen.screens.map { PanelPlacement.Screen(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        guard !screens.isEmpty else { return }
        let main = NSScreen.main.flatMap { m in NSScreen.screens.firstIndex(of: m) } ?? 0
        window.setFrameOrigin(PanelPlacement.noticeOrigin(caret: caret, size: window.frame.size, screens: screens, main: main))
        window.orderFrontRegardless()
    }

    func hide() {
        let act = trimState.beginHide(windowVisible: { window.isVisible })
        if act.shouldOrderOut { window.orderOut(nil) }
        if act.shouldCollapse { performCollapse() }
    }

    func trimIfHidden() {
        if trimState.takeDeferredCollapse(windowVisible: { window.isVisible }) {
            performCollapse()
        }
    }

    private func performCollapse() {
        window.contentView = NSView(frame: .zero)
        window.setContentSize(NSSize(width: 1, height: 1))
    }

    /// The close button: the same as 知道了. `hide()` uses `orderOut`, which does not come through here.
    func windowWillClose(_ notification: Notification) {
        trimState.beginWillClose()
        finish(openSettings: false)
        trimState.endWillClose()
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.trimState.takeDeferredCollapse(windowVisible: { self.window.isVisible }) {
                    self.performCollapse()
                }
            }
        }
    }

    private func finish(openSettings: Bool) {
        guard let done else { return }
        self.done = nil
        done(openSettings)
    }

    /// Title (headline), four paragraphs (the last secondary), then 打開設定 and 知道了 on the right; 20 pt padding, 10 pt spacing.
    private func noticeView() -> NSView {
        let text = Self.width - 40
        func label(_ s: String, font: NSFont = .systemFont(ofSize: NSFont.systemFontSize), color: NSColor = .labelColor) -> NSTextField {
            let l = NSTextField(wrappingLabelWithString: s)
            l.font = font
            l.textColor = color
            l.preferredMaxLayoutWidth = text
            l.isSelectable = false
            return l
        }
        let open = FirstMouseButton(title: EnglishNoticeText.openSettings, target: self, action: #selector(openSettings))
        let ack = FirstMouseButton(title: EnglishNoticeText.acknowledge, target: self, action: #selector(acknowledge))
        let buttons = NSStackView(views: [NSView(), open, ack])
        buttons.orientation = .horizontal
        let stack = NSStackView(views: [
            label(EnglishNoticeText.title, font: .boldSystemFont(ofSize: NSFont.systemFontSize)),
            label(EnglishNoticeText.intro), label(EnglishNoticeText.overwrite), label(EnglishNoticeText.shift),
            label(EnglishNoticeText.how, color: .secondaryLabelColor), buttons,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false
        buttons.widthAnchor.constraint(equalToConstant: text).isActive = true
        stack.widthAnchor.constraint(equalToConstant: Self.width).isActive = true
        return stack
    }

    @objc private func openSettings() { finish(openSettings: true) }
    @objc private func acknowledge() { finish(openSettings: false) }
}

/// The panel can never become key and the app is never active, so the first click on a button must count (as the candidate cells do,
/// CandidateCells.swift `acceptsFirstMouse`); otherwise 知道了 could need two clicks and the owed flag would stay.
private final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
