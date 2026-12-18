import AppKit
import CShanjie
import XCTest
@testable import ShanjieKit
@testable import ShanjieSettingsKit

/// docs/spec/c-abi.md §5.6, docs/spec/macos-shell.md §2.1 (MEM-MODE-SWITCH-1 P-mac): the 速度優先 switch. Real Resources and the real core; the
/// background builds are completed by hand (`HeldPackBuilder`), as in `PackSwitchTests`.
@MainActor
final class AssetModeTests: XCTestCase {
    struct Rig {
        let shell: Shell
        let builder: HeldPackBuilder
        let controller: Controller
        let store: MemoryAssetModeStore
    }

    override func tearDown() {
        // Every Shell build sets the process-wide value before it creates an engine; put it back for whatever runs next in this process.
        _ = shanjie_set_asset_mode(0)
        super.tearDown()
    }

    private func rig(stored: String? = nil) throws -> Rig {
        let names = Set(TestData.files.map(\.name))
        let dir = try XCTUnwrap(TestData.resources(only: names))
        try TestData.addBundledPack(to: dir)
        let builder = HeldPackBuilder()
        let store = MemoryAssetModeStore(stored)
        let shell = Shell(resources: dir, panel: FakePanel(), isSecureInput: { false }, layoutStore: MemoryLayoutStore(), learningDirectory: nil,
                          dialogs: FakeDialogs(), demoteStore: MemoryDemoteStore(), predictionStore: MemoryPredictionStore(), abbreviationStore: MemoryAbbreviationStore(),
                          englishStore: MemoryEnglishStore(overwrite: true), acgPackStore: MemoryAcgPackStore(true), quotePackStore: MemoryQuotePackStore(),
                          glassTintStore: MemoryGlassTintStore(), candidateOrientationStore: MemoryCandidateOrientationStore(), rerankStore: MemoryRerankStore(),
                          rerankRunner: HeldRerankRunner(), profileModeStore: MemoryProfileModeStore(), appProfileStore: MemoryAppProfileStore(),
                          packBuilder: builder, spacingStore: MemorySpacingStore(), assetModeStore: store)
        let c = Controller(shell)
        c.session.activate()
        return Rig(shell: shell, builder: builder, controller: c, store: store)
    }

    // (c) Nothing stored (or anything but "speed") is memory first, the product default.
    func testUnsetIsMemoryFirst() throws {
        for stored in [nil, "memory", "fast"] as [String?] {
            let r = try rig(stored: stored)
            XCTAssertFalse(r.shell.speedFirstOn, "\(String(describing: stored))")
            XCTAssertEqual(r.shell.engine?.assetMode, 0, "\(String(describing: stored)): the first engine is memory first")
        }
        let r = try rig(stored: "speed")
        XCTAssertTrue(r.shell.speedFirstOn)
        XCTAssertEqual(r.shell.engine?.assetMode, 1, "a stored speed choice builds the first engine speed first")
    }

    // The settings program's 速度優先 row (docs/spec/macos-shell.md §9.2, SETTINGS-PROC-1): off by default, and the switch goes through the
    // settings protocol to the same setter and store as `setSpeedFirst`, with the snapshot following.
    func testSettingsProgramSwitchReachesTheShellAndStore() throws {
        let r = try rig()
        let model = SettingsModel(shell: r.shell)
        XCTAssertFalse(model.speedFirst, "memory first by default")
        model.setSpeedFirst(true)
        XCTAssertTrue(r.shell.speedFirstOn)
        XCTAssertEqual(r.store.assetMode, "speed")
        XCTAssertTrue(model.speedFirst, "the snapshot follows")
        r.builder.complete()
        XCTAssertEqual(r.shell.engine?.assetMode, 1)
        model.setSpeedFirst(false)
        XCTAssertEqual(r.store.assetMode, "memory")
        XCTAssertFalse(model.speedFirst)
    }

    // (a) Switching builds a whole new engine with the new mode (never new_shared, which would keep the old engine's mode) and stores the choice.
    func testSwitchBuildsANewEngineWithTheNewMode() throws {
        let r = try rig()
        weak var before = r.shell.engine
        XCTAssertEqual(r.shell.engine?.assetMode, 0)
        r.shell.setSpeedFirst(true)
        XCTAssertEqual(r.store.assetMode, "speed", "stored at once")
        XCTAssertTrue(r.shell.engine === before, "the old engine serves until the new one is ready")
        XCTAssertEqual(r.builder.received, 1)
        r.builder.complete()
        XCTAssertTrue(r.shell.engine !== before)
        XCTAssertEqual(r.shell.engine?.assetMode, 1)
        XCTAssertEqual(r.shell.packBuildShared.last, false, "a mode change is a full build, not new_shared")
        r.shell.setSpeedFirst(false)
        r.builder.complete()
        XCTAssertEqual(r.shell.engine?.assetMode, 0)
        XCTAssertEqual(r.store.assetMode, "memory")
        // A pack switch with the mode unchanged shares the parts again.
        r.shell.setAcgPack(false)
        r.builder.complete()
        XCTAssertEqual(r.shell.packBuildShared.last, true, "same mode: new_shared")
        XCTAssertEqual(r.shell.engine?.assetMode, 0)
    }

    // (b) Change the mode during a composition, then switch a pack, then end the composition: the engine in use at the end has the new mode
    // and the new mask, and the composition kept its engine until it ended.
    func testModeChangeDuringCompositionThenPackSwitchEndsInTheNewMode() throws {
        let r = try rig()
        weak var before = r.shell.engine
        r.controller.type(PackSwitchTests.word)
        XCTAssertTrue(r.shell.composing)
        r.shell.setSpeedFirst(true)
        r.shell.setAcgPack(false)
        while r.builder.pending > 0 { r.builder.complete() }
        XCTAssertTrue(r.shell.engine === before, "the composition keeps its engine")
        XCTAssertEqual(r.controller.client.marked, PackSwitchTests.withPack, "the open composition still has the old engine's pack")
        r.controller.press(Keys.enter)
        XCTAssertTrue(spin { r.shell.engine !== before }, "after the commit the engine is swapped")
        XCTAssertEqual(r.shell.engine?.assetMode, 1)
        XCTAssertEqual(r.shell.loadedPackMask & CoreEngine.packACG, 0)
        // A build overtaken by the later one went to the builder to free (`HeldPackBuilder` holds it until flushed).
        r.builder.flushDisposed()
        XCTAssertEqual(r.shell.engineCounter.live, 1)
    }
}
