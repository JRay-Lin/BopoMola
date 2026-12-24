import AppKit
import ApplicationServices
import Carbon
import ScreenCaptureKit
import ShanjieSettingsKit
import Vision

func ms(since t: ContinuousClock.Instant) -> Int { Int((ContinuousClock.now - t) / .milliseconds(1)) }

/// The focused window and element of one app, asked once per read.
struct Focus {
    let window: AXUIElement
    let frame: CGRect
    let element: AXUIElement?

    /// nil: a password field, no window, or an app that did not answer, so it cannot be told.
    init?(_ pid: pid_t) {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        guard let w = AX.element(AX.attribute(app, kAXFocusedWindowAttribute).value), let f = AX.frame(w) else { return nil }
        let e = AX.attribute(app, kAXFocusedUIElementAttribute)
        guard [.success, .noValue].contains(e.error) else { return nil }
        element = AX.element(e.value); window = w; frame = f
        if let element {
            let sub = AX.attribute(element, kAXSubroleAttribute)
            guard [.success, .noValue, .attributeUnsupported].contains(sub.error), sub.value as? String != kAXSecureTextFieldSubrole else { return nil }
        }
    }
}

enum AX {
    static func attribute(_ e: AXUIElement, _ name: String) -> (value: AnyObject?, error: AXError) {
        var v: AnyObject?
        let r = AXUIElementCopyAttributeValue(e, name as CFString, &v)
        return (r == .success ? v : nil, r)
    }
    static func element(_ v: AnyObject?) -> AXUIElement? {
        guard let v, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }
    static func rect(_ p: AnyObject?, _ s: AnyObject?) -> CGRect? {
        guard let p, let s, CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var r = CGRect.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &r.origin), AXValueGetValue(s as! AXValue, .cgSize, &r.size) else { return nil }
        return r
    }
    static func frame(_ e: AXUIElement) -> CGRect? { rect(attribute(e, kAXPositionAttribute).value, attribute(e, kAXSizeAttribute).value) }

    /// The texts of the window near the caret, but not what the focused field holds. What an element is and where comes first; only a
    /// near one that is no password field is asked for its text. 150 ms and 1500 elements at most.
    static func pieces(_ focus: Focus, area: CGRect) -> [ScreenText.Piece] {
        let begin = ContinuousClock.now
        let names = [kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute] as CFArray
        var out: [ScreenText.Piece] = [], queue = [focus.window], next = 0
        while next < queue.count, next < 1500, ms(since: begin) < 150 {
            let e = queue[next]; next += 1
            if let focused = focus.element, CFEqual(e, focused) { continue }
            AXUIElementSetMessagingTimeout(e, 0.05)
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(e, names, [], &raw) == .success, let v = raw as? [AnyObject], v.count == 5,
                  v[1] as? String != kAXSecureTextFieldSubrole else { continue }
            let frame = rect(v[2], v[3])
            if let frame, frame.width > 1, frame.height > 1, !frame.intersects(area) { continue }
            if let frame, let role = v[0] as? String, let text = text(e, role) { out.append(.init(text: String(text.suffix(1500)), frame: frame)) }
            if let kids = v[4] as? [AXUIElement] { queue += kids }
        }
        return out
    }

    private static func text(_ e: AXUIElement, _ role: String) -> String? {
        switch role {
        case kAXStaticTextRole, kAXTextFieldRole: return attribute(e, kAXValueAttribute).value as? String
        case kAXTextAreaRole:
            // Only what is in view: a long document's value is all of it.
            guard let range = attribute(e, kAXVisibleCharacterRangeAttribute).value else { return nil }
            var v: AnyObject?
            return AXUIElementCopyParameterizedAttributeValue(e, kAXStringForRangeParameterizedAttribute as CFString, range, &v) == .success ? v as? String : nil
        default: return nil
        }
    }
}

enum OCR {
    static func pieces(_ pid: pid_t, window: CGRect, caret: CGRect) async throws -> (pieces: [ScreenText.Piece], area: CGRect) {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        func same(_ f: CGRect) -> Bool {
            abs(f.minX - window.minX) < 2 && abs(f.minY - window.minY) < 2 && abs(f.width - window.width) < 2 && abs(f.height - window.height) < 2
        }
        // Exactly the focused window, or nothing.
        let found = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 && same($0.frame) }
        guard found.count == 1, let w = found.first else { return ([], .zero) }
        let band = CGRect(x: w.frame.minX, y: caret.minY - 640, width: w.frame.width, height: 640 + caret.height + 420).intersection(w.frame).integral
        guard band.width > 40, band.height > 20 else { return ([], .zero) }
        let c = SCStreamConfiguration()
        c.sourceRect = band.offsetBy(dx: -w.frame.minX, dy: -w.frame.minY)
        c.width = Int(band.width * 2); c.height = Int(band.height * 2); c.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: w), configuration: c)
        let r = pane(image, caret: caret.minX - band.minX).offsetBy(dx: band.minX, dy: band.minY)
        guard let part = image.cropping(to: CGRect(x: (r.minX - band.minX) * 2, y: 0, width: r.width * 2, height: band.height * 2)) else { return ([], r) }
        return (try recognize(part).map { o in
            let b = o.1
            return .init(text: o.0, frame: CGRect(x: r.minX + b.minX * r.width, y: r.minY + (1 - b.maxY) * r.height, width: b.width * r.width, height: b.height * r.height))
        }, r)
    }

    /// The part of a window picture (2 pixels a point) typed into, without the sidebars: up to the nearest vertical lines or changes of
    /// background that run along most of its height. In points, 2000 wide at most.
    static func pane(_ image: CGImage, caret: CGFloat) -> CGRect {
        let w = image.width / 2, h = image.height / 8
        var px = [UInt8](repeating: 0, count: w * h * 4), hits = [Int](repeating: 0, count: w + 1)
        px.withUnsafeMutableBytes { b in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB), let c = CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
            c.interpolationQuality = .low
            c.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        for y in 0..<h {
            for x in stride(from: 1, to: w, by: 1) {
                let i = (y * w + x) * 4
                if abs(Int(px[i]) - Int(px[i - 4])) + abs(Int(px[i + 1]) - Int(px[i - 3])) + abs(Int(px[i + 2]) - Int(px[i - 2])) >= 9 { hits[x] += 1 }
            }
        }
        let at = min(max(Int(caret), 0), w), need = max(h * 6 / 10, 1)
        var left = stride(from: at - 4, to: 0, by: -1).first { hits[$0] >= need } ?? 0
        var right = stride(from: at + 4, to: w, by: 1).first { hits[$0] >= need } ?? w
        // Too narrow to be more than the box itself.
        if right - left < 300 { left = 0; right = w }
        if right - left > 2000 { left = max(left, min(at - 1000, right - 2000)); right = left + 2000 }
        return CGRect(x: left, y: 0, width: right - left, height: image.height / 2)
    }

    static func recognize(_ image: CGImage) throws -> [(String, CGRect)] {
        let q = VNRecognizeTextRequest()
        q.recognitionLevel = .accurate
        q.recognitionLanguages = ["zh-Hant", "en-US"]
        q.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([q])
        return (q.results ?? []).compactMap { r in r.topCandidates(1).first.flatMap { $0.confidence >= 0.3 ? ($0.string, r.boundingBox) : nil } }
    }

    /// The first recognition of a process loads the model, 12 seconds the first time a build does it.
    static func warm() -> Int {
        let c = CGContext(data: nil, width: 200, height: 60, bitsPerComponent: 8, bytesPerRow: 800, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: 200, height: 60))
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        NSAttributedString(string: "暖機文字", attributes: [.font: NSFont.systemFont(ofSize: 28)]).draw(at: NSPoint(x: 20, y: 12))
        let t = ContinuousClock.now
        if let i = c.makeImage() { _ = try? recognize(i) }
        return ms(since: t)
    }
}


enum FieldApp {
    static func has(_ pid: pid_t) -> Bool { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier.map(FieldKind.apps.contains) ?? false }
}

actor Reader {
    private var busy = false
    private var warm = false
    private var last: ContinuousClock.Instant?

    /// Recognition stays off until this is done, so that a read never waits for it.
    func prepare() async -> Int {
        let t = await Task.detached(priority: .utility) { OCR.warm() }.value
        warm = true
        return t
    }

    func read(pid: pid_t, caret cocoa: CGRect) async -> (text: ScreenText?, ms: Int) {
        let begin = ContinuousClock.now
        if busy { return (nil, 0) }
        if let last, begin - last < .milliseconds(500) { return (nil, 0) }
        busy = true; last = begin
        defer { busy = false }
        guard AXIsProcessTrusted(), front(pid), let focus = Focus(pid), let top = NSScreen.screens.first?.frame.maxY, cocoa.origin != .zero else { return (nil, ms(since: begin)) }
        let caret = CGRect(x: cocoa.minX, y: top - cocoa.maxY, width: max(cocoa.width, 1), height: max(cocoa.height, 8))
        guard focus.frame.intersects(caret) else { return (nil, ms(since: begin)) }
        let box = focus.element.flatMap(AX.frame).flatMap { $0.width > 100 && $0.insetBy(dx: -4, dy: -4).intersects(caret) ? $0 : nil }
        let left = min(box?.minX ?? .infinity, caret.minX - 500), right = max(box?.maxX ?? 0, caret.minX + 500)
        var area = CGRect(x: left, y: caret.minY - 640, width: right - left, height: 640 + caret.height + 420), way = "ax"
        // An app whose accessibility tree `field` turned on keeps to recognition: walking the tree would keep its main thread busy.
        var text = ScreenText(FieldApp.has(pid) ? [] : AX.pieces(focus, area: area), caret: caret)
        if text.count < 20, warm, CGPreflightScreenCaptureAccess(), front(pid) {
            let seen = (try? await OCR.pieces(pid, window: focus.frame, caret: caret)) ?? ([], .zero)
            text = ScreenText(seen.pieces, caret: caret); area = seen.area; way = "ocr"
        }
        // The user may have moved on meanwhile: to another app, window, or a password field.
        guard front(pid), let now = Focus(pid), CFEqual(now.window, focus.window) else { return (nil, ms(since: begin)) }
        log.notice("SCREEN way=\(way, privacy: .public) window=\(focus.frame.width)x\(focus.frame.height) caret=\(caret.minX - focus.frame.minX),\(caret.minY - focus.frame.minY) area=\(area.minX - focus.frame.minX)+\(area.width) y=\(area.minY - focus.frame.minY)+\(area.height)")
        return (text, ms(since: begin))
    }

    /// What is typed into in an app that has text fields and terminals. An Electron app builds its accessibility tree only when asked, about two
    /// seconds later: until then the answer is `unknown`. Kinds and times are logged, never a class or a text.
    func field(pid: pid_t) async -> FieldKind {
        let begin = ContinuousClock.now
        guard FieldApp.has(pid), AXIsProcessTrusted() else { return .unknown }
        var (kind, error) = focused(pid)
        // The tree follows a change of focus some milliseconds later (4 to 9 measured): just after one it may still name the chat box.
        if kind == .text {
            try? await Task.sleep(for: .milliseconds(40))
            (kind, error) = focused(pid)
        }
        log.notice("SCREEN field=\(kind.rawValue) err=\(error.rawValue) ms=\(ms(since: begin))")
        return kind
    }

    private func focused(_ pid: pid_t) -> (FieldKind, AXError) {
        guard front(pid) else { return (.unknown, .success) }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        let focused = AX.attribute(app, kAXFocusedUIElementAttribute)
        guard let e = AX.element(focused.value) else {
            // Once per process of the app. It lasts until that app quits.
            if focused.error == .noValue, !asked.contains(pid),
               AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success { asked.insert(pid) }
            return (.unknown, focused.error)
        }
        AXUIElementSetMessagingTimeout(e, 0.05)
        let sub = AX.attribute(e, kAXSubroleAttribute), classes = AX.attribute(e, "AXDOMClassList")
        guard [.success, .noValue, .attributeUnsupported].contains(sub.error) else { return (.unknown, sub.error) }
        let kind = FieldKind.of(role: AX.attribute(e, kAXRoleAttribute).value as? String, subrole: sub.value as? String, classes: classes.value as? [String])
        // The user may have moved on meanwhile.
        return (front(pid) ? kind : .unknown, classes.error)
    }
    private var asked: Set<pid_t> = []

    /// Password fields turn secure input on, in web pages too.
    private func front(_ pid: pid_t) -> Bool {
        !IsSecureEventInputEnabled() && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }
}
