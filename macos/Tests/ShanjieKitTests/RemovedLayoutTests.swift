import XCTest
@testable import ShanjieKit
@testable import ShanjieSettingsKit

/// A `LayoutStore` over a UserDefaults domain, with the app's keys, so a preference saved by an earlier version can be planted.
@MainActor
private final class DomainLayoutStore: LayoutStore {
    let domain: UserDefaults
    init(_ domain: UserDefaults) { self.domain = domain }
    var punctLayout: String? {
        get { domain.string(forKey: "punctLayout") }
        set { domain.set(newValue, forKey: "punctLayout") }
    }
    var shiftEnterCommitOnly: Bool? {
        get { domain.object(forKey: "shiftEnterCommitOnly") as? Bool }
        set { domain.set(newValue, forKey: "shiftEnterCommitOnly") }
    }
}

/// The Eten, Double Pinyin and Hanyu Pinyin layouts are gone: what an earlier version saved must still start the standard keyboard.
@MainActor
final class RemovedLayoutTests: XCTestCase {
    private static let suite = "shanjie.tests.removed-layouts"
    private var domain: UserDefaults!

    override func setUp() async throws {
        domain = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        domain.removePersistentDomain(forName: Self.suite)
    }

    override func tearDown() async throws { domain.removePersistentDomain(forName: Self.suite) }

    private func makeShell() throws -> Shell {
        let shell = Shell(resources: try XCTUnwrap(TestData.resources()), panel: FakePanel(), isSecureInput: { false },
                          layoutStore: DomainLayoutStore(domain), learningDirectory: nil, dialogs: FakeDialogs(), demoteStore: MemoryDemoteStore(),
                          predictionStore: MemoryPredictionStore(), abbreviationStore: MemoryAbbreviationStore(), englishStore: MemoryEnglishStore(),
                          acgPackStore: MemoryAcgPackStore(), quotePackStore: MemoryQuotePackStore(), glassTintStore: MemoryGlassTintStore(),
                          candidateOrientationStore: MemoryCandidateOrientationStore(), rerankStore: MemoryRerankStore(), rerankRunner: HeldRerankRunner(),
                          profileModeStore: MemoryProfileModeStore(), appProfileStore: MemoryAppProfileStore(), spacingStore: MemorySpacingStore())
        XCTAssertNotNil(shell.engine)
        return shell
    }

    func testStoredLayoutsAllStartStandard() throws {
        for stored in ["eten", "flypy", "pinyin", "", "garbage"] {
            domain.set(stored, forKey: "layout")
            let c = Controller(try makeShell())
            c.session.activate()
            c.type("su3")
            XCTAssertEqual(c.client.marked, "你", "stored layout \"\(stored)\"")
        }
    }

    func testStoredPinyinPunctuationFallsBackToApple() throws {
        XCTAssertEqual(PunctLayout(stored: "pinyin"), .apple)
        domain.set("pinyin", forKey: "punctLayout")
        let shell = try makeShell()
        XCTAssertEqual(shell.punctLayout, .apple)
        XCTAssertEqual(shell.punctLayout.code, 0)
    }

    func testMenuHasNoLayoutItems() throws {
        let c = Controller(try makeShell())
        let titles = c.session.menu.map(\.title)
        XCTAssertFalse(titles.isEmpty)
        for gone in ["標準鍵盤", "倚天鍵盤", "雙拼", "漢語拼音"] { XCTAssertFalse(titles.contains(gone), gone) }
    }

    func testLayoutCommandsAreRejected() {
        for line in [#"{"t":"set","k":"layout","v":"standard"}"#, #"{"t":"set","k":"shuangpinScheme","v":"gb"}"#,
                     #"{"t":"set","k":"punctLayout","v":"pinyin"}"#,
                     #"{"t":"importShuangpin"}"#, #"{"t":"cancelShuangpinImport"}"#, #"{"t":"resetShuangpinScheme"}"#] {
            XCTAssertThrowsError(try SettingsCommand.decode(Data(line.utf8)), line)
        }
    }
}
