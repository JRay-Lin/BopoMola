import AppKit
import CShanjie
import XCTest
@testable import ShanjieKit

/// 空白鍵 (docs/spec/keys-and-composition.md §4.1.3, docs/spec/macos-shell.md §9.3): the preference, its default, the settings window, every engine
/// `build()` makes, the Space that waits for the rerank, and the left context without trailing spaces (docs/spec/learning.md §2.2). What Space does is
/// the core's (core/tests/engine_space_behavior.rs).
@MainActor
final class SpaceBehaviorShellTests: XCTestCase {
    private var resources: URL!

    override func setUp() async throws {
        resources = try XCTUnwrap(TestData.resources())
    }

    private func makeShell(_ store: MemoryHalfPunctStore) -> Shell {
        Shell(resources: resources, panel: FakePanel(), isSecureInput: { false }, layoutStore: MemoryLayoutStore(),
              learningDirectory: nil, dialogs: FakeDialogs(), demoteStore: MemoryDemoteStore(), predictionStore: MemoryPredictionStore(),
              abbreviationStore: MemoryAbbreviationStore(), englishStore: MemoryEnglishStore(), acgPackStore: MemoryAcgPackStore(),
              quotePackStore: MemoryQuotePackStore(), glassTintStore: MemoryGlassTintStore(),
              candidateOrientationStore: MemoryCandidateOrientationStore(), rerankStore: MemoryRerankStore(), rerankRunner: HeldRerankRunner(),
              profileModeStore: MemoryProfileModeStore(), appProfileStore: MemoryAppProfileStore(), spacingStore: MemorySpacingStore(),
              halfPunctStore: store)
    }

    private let space = ShanjieKey(kind: KeyMap.space, ch: 0, modifiers: 0)

    func testDefaultIsTheRulesAsTheyAreThenEachChoice() {
        let store = MemoryHalfPunctStore()
        let shell = makeShell(store)
        let model = SettingsModel(shell: shell)
        let c = Controller(shell)
        c.session.activate()
        XCTAssertEqual(model.spaceBehavior, .original)
        XCTAssertNil(store.spaceBehavior, "an untouched setting writes nothing")
        XCTAssertEqual(SpaceBehavior(stored: "bogus"), .original, "an unknown stored value is the rules as they are")

        c.type("su3 ")
        XCTAssertEqual(c.client.text, "", "original: Space opens the window, nothing is sent")
        c.press(Keys.esc)
        c.press(Keys.esc)

        model.setSpaceBehavior(.commit)
        XCTAssertEqual(store.spaceBehavior, "commit")
        c.type("su3 ")
        XCTAssertEqual(c.client.text, "你 ", "commit: the composition and one space go to the app")
        XCTAssertEqual(c.client.marked, "")

        model.setSpaceBehavior(.compose)
        XCTAssertEqual(store.spaceBehavior, "compose")
        c.type("su3 ")
        XCTAssertEqual(c.client.marked, "你 ", "compose: the space stays in the composition")
        XCTAssertEqual(c.client.text, "你 ")
    }

    func testEveryEngineBuildReceivesIt() {
        let store = MemoryHalfPunctStore(spaceBehavior: "commit")
        let shell = makeShell(store)
        let model = SettingsModel(shell: shell)
        XCTAssertEqual(model.spaceBehavior, .commit, "a saved value is read")
        let c = Controller(shell)
        c.session.activate()
        model.selectLayout(.eten)
        model.selectLayout(.standard)
        c.type("su3 ")
        XCTAssertEqual(c.client.text, "你 ", "the rebuilt engine has the setting")
        let fresh = Controller(makeShell(store))
        fresh.session.activate()
        fresh.type("su3 ")
        XCTAssertEqual(fresh.client.text, "你 ", "and so has a new shell")
    }

    func testGreyedInDoublePinyinAndHanyuPinyinWithTheValueKept() {
        let shell = makeShell(MemoryHalfPunctStore(spaceBehavior: "compose"))
        let model = SettingsModel(shell: shell)
        XCTAssertTrue(model.spaceBehaviorEnabled)
        for layout in [InputMode.flypy, .pinyin] {
            model.selectLayout(layout)
            XCTAssertFalse(model.spaceBehaviorEnabled, "\(layout)")
            XCTAssertEqual(model.spaceBehavior, .compose, "\(layout): the value is kept")
        }
        model.selectLayout(.eten)
        XCTAssertTrue(model.spaceBehaviorEnabled)
    }

    /// Only the Space that commits waits for the rerank: not the first tone of an unfinished syllable, not one in the middle, not compose mode.
    func testOnlyTheCommittingSpaceIsACommitKey() {
        let store = MemoryHalfPunctStore(spaceBehavior: "commit")
        let shell = makeShell(store)
        let model = SettingsModel(shell: shell)
        let c = Controller(shell)
        c.session.activate()
        c.type("su")
        XCTAssertFalse(c.session.spaceCommits(space), "an unfinished syllable: Space is the first tone")
        c.type("3")
        XCTAssertTrue(c.session.spaceCommits(space))
        XCTAssertFalse(c.session.spaceCommits(ShanjieKey(kind: KeyMap.space, ch: 0, modifiers: 1)), "a modified Space")
        c.press(123) // left arrow
        XCTAssertFalse(c.session.spaceCommits(space), "the cursor is not at the end")
        c.press(124) // right arrow
        model.setSpaceBehavior(.compose)
        XCTAssertFalse(c.session.spaceCommits(space), "compose mode never commits")
    }

    // MARK: docs/spec/learning.md §2.2: trailing spaces are not left context

    func testTrailingSpacesAreNotLeftContext() {
        let cases: [(String, String?, String?)] = [
            ("你好 ", "你好", "你好"), ("你好\u{3000}", "你好", "你好"), ("你好 \t ", "你好", "你好"),
            ("Hello ", "Hello", nil), ("第一行\n  ", nil, nil), ("  ", nil, nil), ("你 好", "你 好", "好"),
        ]
        for (before, raw, han) in cases {
            XCTAssertEqual(LeftContext.raw(before, truncated: false), raw, "raw \(before.debugDescription)")
            XCTAssertEqual(LeftContext.han(before, truncated: false), han, "han \(before.debugDescription)")
        }
    }

    func testAfterACommitWithASpaceTheNextCompositionStillSeesTheText() {
        let c = Controller(makeShell(MemoryHalfPunctStore(spaceBehavior: "commit")))
        c.session.activate()
        c.client.before = "今天"
        c.type("su3 ")
        XCTAssertEqual(c.client.text, "你 ")
        let left = c.readLeft()
        XCTAssertEqual(left.text, "今天你", "the space the commit added is not context")
        XCTAssertEqual(left.last, " ", "cjk-spacing still sees the space before the cursor")
    }
}
