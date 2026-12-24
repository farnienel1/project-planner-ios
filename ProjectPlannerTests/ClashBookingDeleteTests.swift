import XCTest
@testable import Project_Planner

/// Owner 20 Dec, row 16: "deleting a booking from a Warnings clash card deletes only that booking" — never the whole
/// clash, and not when the delete was refused.
@MainActor
final class ClashBookingDeleteTests: XCTestCase {
    func testDeletingABookingFromAClashCardNeverDismissesTheClash() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views/WarningsDetailView.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "private func removeClashEntry("))
        let end = try XCTUnwrap(text.range(of: "// MARK: - Clash approval", range: start.upperBound..<text.endIndex))
        let body = text[start.upperBound..<end.lowerBound]
        XCTAssertFalse(body.contains("dismissWarning"))
        XCTAssertEqual(body.components(separatedBy: ".deleteBooking(").count - 1, 3)
        XCTAssertTrue(body.contains("if case .refused(let message) = result { refreshMessage = message }"), "a refused delete says why")
    }

    private func clash(_ key: String, bookings: Int) -> Warning {
        let entries = (0..<bookings).map { index in
            Warning.ClashTimelineEntry(
                bookingId: UUID(), managerBookingId: nil, jobNumber: nil, siteName: nil, isSmallWorks: false,
                locationLabel: "TEST-Job \(index)", timeLabel: "Custom", startMinutes: 480, endMinutes: 720, hoursLabel: "4h"
            )
        }
        return Warning(
            resolutionKey: key, type: .operativeBookingClash, title: "Booking clash", message: "TEST", severity: .high,
            occurrenceDate: Date(),
            operativeClash: Warning.OperativeClashWarningDetails(
                operativeId: UUID(), operativeName: "TEST-Sam", date: Date(),
                bookingAId: entries[0].bookingId, bookingBId: entries[1].bookingId, entryA: entries[0], entryB: entries[1],
                overlapMinutes: 240, overlapSummary: "", overlapDetail: "", entries: entries, pairs: nil
            ),
            managerClash: nil, unbookedLabour: nil, annualLeave: nil, materialsCutoff: nil, bookingClashDetails: nil, operativeEmail: nil
        )
    }

    /// Owner 16 Nov, decision 11: `allWarningsClear` when the list is empty after the person's own action. The card is still
    /// listed until the rescan, so it is known from the card: the only one, with two bookings.
    func testDeletingFromTheOnlyCardOfTwoClearsTheList() {
        let two = clash("A", bookings: 2)
        XCTAssertTrue(WarningsDetailView.deleteClearsList(two, active: [two]))
        XCTAssertFalse(WarningsDetailView.deleteClearsList(two, active: [two, clash("B", bookings: 2)]), "another card is left")
        let three = clash("C", bookings: 3)
        XCTAssertFalse(WarningsDetailView.deleteClearsList(three, active: [three]), "the other two may still clash")
    }

    func testAllClearPlaysOnlyWhenTheDeleteWentThrough() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views/WarningsDetailView.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        for outcome in [
            "bookingStore.deleteOutcome(of: booking)", "managerScheduleStore.deleteOutcome(of: booking)",
            "bookingStore.deleteOutcome(of: opBooking)",
        ] {
            XCTAssertTrue(text.contains("if clearsList, \(outcome) == .saved {"), outcome)
        }
    }
}
