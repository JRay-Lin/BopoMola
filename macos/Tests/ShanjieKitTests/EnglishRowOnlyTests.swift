import AppKit
import XCTest
@testable import ShanjieKit

/// docs/spec/macos-shell.md §14: the macOS shell has no Chinese prediction row; the row of an open English run stays, and Tab never leaves a
/// composition for the app.
@MainActor
final class EnglishRowOnlyTests: XCTestCase {
    override func setUp() async throws { GhostSpike.defaults = MemoryDefaults() }
    override func tearDown() async throws { GhostSpike.defaults = .standard }

    private let tab: UInt16 = 48, down: UInt16 = 125

    private final class Completer: GhostCompleter {
        var pending: (@MainActor (String?) -> Void)?
        func complete(_ context: String, screen: String, done: @escaping @MainActor (String?) -> Void) { pending = done }
        func cancel() { pending = nil }
        func prepare() {}
        func forget() { pending = nil }
        func answer(_ t: String?) { let p = pending; pending = nil; p?(t) }
    }

    /// `ghost`: 0 is the ghost text off, 2 on.
    private func make(ghost: Int = 0) throws -> (c: Controller, model: Completer) {
        let shell = Shell(resources: try XCTUnwrap(TestData.resources()), panel: FakePanel(), isSecureInput: { false }, layoutStore: MemoryLayoutStore(),
                          learningDirectory: nil, dialogs: FakeDialogs(), demoteStore: MemoryDemoteStore(), englishStore: MemoryEnglishStore(true, overwrite: true), acgPackStore: MemoryAcgPackStore(),
                          quotePackStore: MemoryQuotePackStore(), glassTintStore: MemoryGlassTintStore(),
                          candidateOrientationStore: MemoryCandidateOrientationStore(), rerankStore: MemoryRerankStore(), rerankRunner: HeldRerankRunner(),
                          profileModeStore: MemoryProfileModeStore(), appProfileStore: MemoryAppProfileStore(), spacingStore: MemorySpacingStore())
        let model = Completer(); shell.ghostCompleter = model
        GhostSpike.mode = ghost
        let c = Controller(shell, bundle: "com.apple.MobileSMS")
        c.client.before = "今天好累，"
        c.session.activate()
        return (c, model)
    }

    func testChineseTypingNeverShowsAList() throws {
        for ghost in [0, 2] {
            for answer in [nil, "", "早點"] as [String?] {
                let (c, model) = try make(ghost: ghost)
                for k in "ji3vu;3ck s" {  // 我想喝ㄋ, with one Space that opens nothing more than the character's own window
                    c.type(String(k))
                    if k != " " { XCTAssertFalse(c.panel.visible, "\(ghost) \(k) before the answer") }
                    model.answer(answer)
                    if k != " " { XCTAssertFalse(c.panel.visible, "\(ghost) \(k) after the answer") }
                }
            }
        }
    }

    /// Nothing to accept: the key neither takes a word nobody sees, nor sends the composition, nor reaches the app.
    func testTabWithNothingToTakeIsEaten() throws {
        for ghost in [0, 2] {
            for keys in ["s", "su", "su3", "su3cl3", "su3c"] {
                for flags in [[], .shift] as [NSEvent.ModifierFlags] {
                    let (c, model) = try make(ghost: ghost)
                    c.type(keys)
                    let marked = c.client.marked
                    for step in ["waiting", "no answer"] {
                        XCTAssertTrue(c.press(tab, flags: flags), "\(ghost) \(keys) \(step)")
                        XCTAssertEqual(c.client.marked, marked); XCTAssertEqual(c.client.text, "")
                        XCTAssertFalse(c.panel.visible); XCTAssertLessThan(c.session.shell.candidateSelected, 0)
                        model.answer(nil)
                    }
                }
            }
        }
    }

    func testTabWithNothingComposedIsTheApps() throws {
        let (c, _) = try make()
        for flags in [[], .shift] as [NSEvent.ModifierFlags] { XCTAssertFalse(c.press(tab, flags: flags)) }
    }

    func testShiftTabKeepsTheGhostTextAndWhatWasAccepted() throws {
        let (c, model) = try make(ghost: 2)
        c.type("ji3vu;3"); model.answer("早點")
        XCTAssertTrue(c.press(tab, flags: .shift))
        XCTAssertEqual(c.session.shell.ghost, "早點"); XCTAssertEqual(c.client.text, "")
        XCTAssertTrue(c.press(tab)); XCTAssertEqual(c.client.marked, "我想早點")
        for flags in [.shift, .capsLock, [.shift, .capsLock]] as [NSEvent.ModifierFlags] {
            XCTAssertTrue(c.press(tab, flags: flags))
            XCTAssertEqual(c.client.marked, "我想早點"); XCTAssertEqual(c.client.text, "")
        }
    }

    /// ↓ opens the character's own candidates on a finished syllable, and does nothing on an unfinished one.
    func testDownOpensTheHomophones() throws {
        for ghost in [0, 2] {
            let (c, _) = try make(ghost: ghost)
            c.type("g4")
            XCTAssertTrue(c.press(down)); XCTAssertTrue(c.panel.visible); XCTAssertEqual(c.panel.selected, 0)
            XCTAssertTrue(c.panel.items.allSatisfy { $0.count == 1 }, "no predicted word among them: \(c.panel.items)")
            c.press(Keys.esc)
            c.type("s"); let marked = c.client.marked
            XCTAssertTrue(c.press(down))
            XCTAssertFalse(c.panel.visible); XCTAssertEqual(c.client.marked, marked); XCTAssertEqual(c.client.text, "")
        }
    }

    func testTabEntersTheEnglishRunsRow() throws {
        for ghost in [0, 2] {
            let (c, _) = try make(ghost: ghost)
            c.type("su3"); c.type("k", flags: .shift)
            XCTAssertTrue(c.panel.visible); XCTAssertEqual(c.panel.selected, -1)
            let row = c.panel.items; XCTAssertTrue(row.contains("K書"))
            XCTAssertTrue(c.press(tab, flags: .shift)); XCTAssertEqual(c.panel.selected, -1)
            XCTAssertTrue(c.press(tab)); XCTAssertEqual(c.panel.selected, 0)
            XCTAssertTrue(c.press(Keys.enter)); XCTAssertEqual(c.client.marked, "你" + row[0]); XCTAssertEqual(c.client.text, "")
        }
    }

    /// Nothing completes the run, so there is a hint and no row.
    func testTabOnTheHintIsEaten() throws {
        let (c, _) = try make()
        c.type("k", flags: .shift); c.type("ezqxj")
        XCTAssertNotNil(c.panel.hint)
        for flags in [[], .shift] as [NSEvent.ModifierFlags] {
            XCTAssertTrue(c.press(tab, flags: flags))
            XCTAssertEqual(c.client.marked, "Kezqxj"); XCTAssertEqual(c.client.text, ""); XCTAssertNotNil(c.panel.hint)
        }
    }
}
