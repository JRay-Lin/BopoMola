import XCTest
@testable import ShanjieKit
@testable import ShanjieSettingsKit

@MainActor
final class TrimMemoryTests: XCTestCase {
    private var resources: URL!

    override func setUp() async throws {
        resources = try XCTUnwrap(TestData.resources())
    }

    private func makeShell() -> Shell {
        Shell(resources: resources, panel: FakePanel(), isSecureInput: { false }, layoutStore: MemoryLayoutStore(),
              learningDirectory: nil, dialogs: FakeDialogs(), demoteStore: MemoryDemoteStore(), predictionStore: MemoryPredictionStore(),
              abbreviationStore: MemoryAbbreviationStore(), englishStore: MemoryEnglishStore(), acgPackStore: MemoryAcgPackStore(), quotePackStore: MemoryQuotePackStore(),
              glassTintStore: MemoryGlassTintStore(), candidateOrientationStore: MemoryCandidateOrientationStore(),
              rerankStore: MemoryRerankStore(), rerankRunner: HeldRerankRunner(), profileModeStore: MemoryProfileModeStore(),
              appProfileStore: MemoryAppProfileStore(), spacingStore: MemorySpacingStore())
    }

    func testTrimMemoryWhileIdleAllowsSubsequentTyping() throws {
        let shell = makeShell()
        let c = Controller(shell)
        c.session.activate()

        // Calling CoreEngine.trimMemory() directly returns 0 (SHANJIE_OK), and Shell.trimMemory() is safe while idle.
        let engine = try XCTUnwrap(shell.engine)
        XCTAssertEqual(engine.trimMemory(), 0)
        shell.trimMemory()

        c.type("su3cl3")
        XCTAssertEqual(c.client.marked, "你好")
        c.press(Keys.enter)
        XCTAssertEqual(c.client.text, "你好")
        XCTAssertEqual(c.client.marked, "")
    }

    func testTrimMemoryMidCompositionPreservesPreeditAndCommits() {
        let shell = makeShell()
        let c = Controller(shell)
        c.session.activate()

        c.type("su3cl3")
        XCTAssertEqual(c.client.marked, "你好")

        // Low-memory trim mid-composition must not disturb the active preedit or composition.
        shell.trimMemory()
        XCTAssertEqual(c.client.marked, "你好")
        XCTAssertEqual(c.client.text, "")

        c.press(Keys.enter)
        XCTAssertEqual(c.client.text, "你好")
        XCTAssertEqual(c.client.marked, "")

        // Idle trim after commit leaves the engine ready for subsequent typing.
        shell.trimMemory()
        c.type("su3cl3")
        XCTAssertEqual(c.client.marked, "你好")
        c.press(Keys.enter)
        XCTAssertEqual(c.client.text, "你好你好")
    }
}
