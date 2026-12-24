import XCTest
@testable import Project_Planner

/// Owner, 24 Dec: the talk library is in the website's order, by trade in a fixed order and A to Z inside each
/// (`toolboxTalkPicker`, RULEBOOK 1.162.0 §39). Expected values checked in node against the packed script.
final class ToolboxTalkOrderTests: XCTestCase {
    private typealias Row = (id: String, title: String, trade: String, uploaded: Bool)

    func testTradesAndTitles() {
        let own: [Row] = [
            (id: "U1", title: "My ladder talk", trade: "Electrical", uploaded: true),
            (id: "U5", title: "Zed", trade: "Glazing", uploaded: true),
        ]
        let order = CanonicalBusinessEngine.toolboxTalkOrder(own)
        XCTAssertEqual(order.trades, [
            "General", "Electrical", "Mechanical", "Plumbing & Gas", "Groundworks", "Scaffolding", "Brick & Block",
            "Joinery", "Drylining", "Painting", "Roofing", "Demolition", "Steel Fixing", "Plant", "Glazing",
        ])
        XCTAssertEqual(order.position.count, 570, "568 built-in talks and the job's two")
        XCTAssertEqual(order.position["TBT-GEN-035"], 0, "Abrasive Wheels & Cut-Off Saws")
        XCTAssertEqual(order.position["U5"], 569)
        XCTAssertEqual(
            order.sorted(["U5", "TBT-MEC-022", "U1", "TBT-GEN-001", "TBT-GEN-035"], id: { $0 }),
            ["TBT-GEN-035", "TBT-GEN-001", "U1", "TBT-MEC-022", "U5"]
        )
    }

    /// A job can hold all the built-in talks; each keeps its library title, and asking for all of them stays quick (the
    /// library is read once, not once a talk).
    func testBuiltInTitlesAreReadOnce() {
        let talks = ToolboxTalkLibrary.listed(stored: [])
        let started = Date()
        XCTAssertEqual(talks.map(\.displayTitle), talks.map(\.title))
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    /// Never hidden: a talk the rulebook does not list keeps its place, after the others.
    func testAnUnknownTalkStays() {
        let order = CanonicalBusinessEngine.toolboxTalkOrder([])
        XCTAssertEqual(order.sorted(["X2", "TBT-GEN-001", "X1"], id: { $0 }), ["TBT-GEN-001", "X2", "X1"])
    }

    /// A stored built-in talk ("trade" as its category) stays in its trade.
    func testAStoredBuiltInTalkKeepsItsPlace() throws {
        let talk = try XCTUnwrap(ToolboxTalkLibrary.listed(stored: []).first { $0.id == "TBT-MEC-022" })
        XCTAssertEqual(ToolboxTalkLibrary.sectionTrade(talk), "Mechanical")
        let row: Row = (id: talk.id, title: talk.displayTitle, trade: ToolboxTalkLibrary.sectionTrade(talk), uploaded: false)
        XCTAssertEqual(
            CanonicalBusinessEngine.toolboxTalkOrder([row]).position,
            CanonicalBusinessEngine.toolboxTalkOrder([]).position
        )
    }
}
