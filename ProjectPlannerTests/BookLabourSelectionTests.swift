import XCTest
@testable import Project_Planner

/// Book labour restyle (UI only, web #489): "Select all" ticks exactly the listed people, and with every listed
/// person ticked it reads "Clear" and clears the ticks.
final class BookLabourSelectionTests: XCTestCase {
    func testSelectAllTicksExactlyTheListedPeople() {
        let ids = ["a", "b", "c"]
        XCTAssertFalse(BookLabourSelection.allSelected(candidateIds: ids, selected: ["a"]))
        XCTAssertEqual(BookLabourSelection.afterSelectAll(candidateIds: ids, selected: ["a"]), ["a", "b", "c"])
        // A tick left from a person no longer listed is not kept.
        XCTAssertEqual(BookLabourSelection.afterSelectAll(candidateIds: ids, selected: ["gone"]), ["a", "b", "c"])
    }

    func testWithEveryoneTickedSelectAllClears() {
        let ids = ["a", "b"]
        XCTAssertTrue(BookLabourSelection.allSelected(candidateIds: ids, selected: ["a", "b"]))
        XCTAssertEqual(BookLabourSelection.afterSelectAll(candidateIds: ids, selected: ["a", "b"]), [])
        XCTAssertTrue(BookLabourSelection.allSelected(candidateIds: ids, selected: ["a", "b", "extra"]))
    }

    /// Guardrail 7: the restyle keeps every way into a booking and the Continue conditions.
    func testRestyleKeepsTheHandlersAndContinueConditions() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views/BookLabourFlowView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(source.contains("isEnabled: !(selectedPersonIds.isEmpty || blocks?.isEmpty != true)"))
        XCTAssertTrue(source.contains("guard let blocks, blocks.isEmpty else { return }\n                beginBooking(people: selectedPeople)"))
        XCTAssertTrue(source.contains("beginBooking(people: [person])"))
        XCTAssertTrue(source.contains("accessibilityIdentifier(\"bookLabourFlow.continue\")") || source.contains("accessibilityIdentifier: \"bookLabourFlow.continue\""))
    }

    /// UI only: the loading, "Everyone is booked" and no-access states sit in the same navy band and content sheet as
    /// the list, with the same words and the Close button's id unchanged.
    func testEmptyAndGateStatesUseTheBookLabourFrame() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views/BookLabourFlowView.swift")
        let source = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(source.contains("private func bookLabourStatePage<Content: View>"))
        XCTAssertTrue(source.contains("bookLabourStatePage(content)"), "the gate screens (loading, no access)")
        XCTAssertGreaterThanOrEqual(source.components(separatedBy: "bookLabourStatePage {").count - 1, 3,
                                    "viewer pending, no access, everyone booked")
        XCTAssertTrue(source.contains("\"Everyone is booked\""))
        XCTAssertTrue(source.contains("description: Text(\"No unbooked team members for this day.\")"))
        XCTAssertTrue(source.contains("BookLabourCopy.noAccessTitle"))
        XCTAssertTrue(source.contains("JobSchedulingAccessCopy.noAccessTitle"))
        XCTAssertTrue(source.contains(".accessibilityIdentifier(\"bookLabour.noAccess.close\")"))
    }
}
