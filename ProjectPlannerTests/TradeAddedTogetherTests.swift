import XCTest
@testable import Project_Planner

/// Two people add a trade to one of the company's lists in the same second, or a phone sends its own later: both trades
/// stay. The rulebook says whether a trade is new; only the new one is added to the list as the server has it.
final class TradeAddedTogetherTests: XCTestCase {
    func testTheNewTradesAreTheEndOfTheRulebooksList() throws {
        // Stored with a double: the list is read without it, and the new ones come after what is read.
        let stored: [String: Any] = ["trades": ["Tiler", " tiler ", "Roofer"]]
        let before = try XCTUnwrap(CanonicalBusinessEngine.parseTradeTypeInventory(stored))
        XCTAssertEqual(before, ["Tiler", "Roofer"])
        let answer = try XCTUnwrap(CanonicalBusinessEngine.tradeTypeInventoryWriteFields(stored: stored, incoming: ["ROOFER", " Glazier ", "Plasterer"]))
        XCTAssertEqual(try XCTUnwrap(answer).dropFirst(before.count).map { $0 }, ["Glazier", "Plasterer"])
        let nothing = try XCTUnwrap(CanonicalBusinessEngine.tradeTypeInventoryWriteFields(stored: stored, incoming: ["tiler"]))
        XCTAssertNil(nothing, "nothing new: nothing is written")
    }

    func testBothListsAreAddedToAndNeverWrittenWhole() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func body(_ path: String, _ function: String) throws -> Substring {
            let source = try String(contentsOf: root.appendingPathComponent("Project Planner/\(path)"), encoding: .utf8)
            let start = try XCTUnwrap(source.range(of: "func \(function)("), function)
            return source[start.upperBound...].prefix(1200)
        }
        let variation = try body("Core/FirebaseBackend+Variations.swift", "addCustomVariationTrade")
        XCTAssertTrue(variation.contains("[\"customTrades\": FieldValue.arrayUnion([trimmed])], merge: true"))
        let inventory = try body("FirebaseBackend.swift", "mergeOrganizationTradeTypes")
        XCTAssertTrue(inventory.contains("[\"trades\": FieldValue.arrayUnion(added)]"))
    }
}
