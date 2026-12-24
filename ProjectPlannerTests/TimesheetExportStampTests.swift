import XCTest
@testable import Project_Planner

/// RULEBOOK 1.142.0 §8 `timesheetExportStampDecision`: what Export's stamp does to the sheet it reads in its transaction.
/// The iPhone's own check looked at the late extras only when the sheet still had some, so an extra deleted while the
/// export was being prepared was exported and paid from the signed copy.
@MainActor
final class TimesheetExportStampTests: XCTestCase {
    private let at: [String: Any] = ["seconds": 1_793_577_600, "nanoseconds": 0]

    private func decision(exported: Bool = false, next: Bool = false, lateExtraInCopy: Bool = false) -> String? {
        var stored: [String: Any] = [
            "userId": "sam", "operativeSignedAt": at, "managerSignedAt": at,
            "priceWorkEntries": [[String: Any]](), "expenseEntries": [[String: Any]](),
        ]
        if exported { stored["exportedAt"] = at }
        let late: [[String: Any]] = [
            ["id": "X1", "title": "Fuel", "amount": 12, "decision": "approved", "lateExtra": true, "date": at],
        ]
        let expenses: [[String: Any]] = lateExtraInCopy ? late : []
        let copy: [String: Any] = [
            "approvedAt": at, "approvedByUserId": "mia", "approvedByName": "Mia Test",
            "lines": [[String: Any]](), "priceWork": [[String: Any]](), "expenses": expenses,
        ]
        return CanonicalBusinessEngine.timesheetExportStampDecision(
            stored: stored, nextVersionExists: next, weeklyReportOverride: copy, sheetDocId: "timesheet_sam_2026-11-02"
        )
    }

    func testEachAnswer() {
        XCTAssertEqual(decision(), "stamped")
        XCTAssertEqual(decision(exported: true), "already-exported")
        XCTAssertEqual(decision(next: true), "superseded")
        XCTAssertEqual(decision(lateExtraInCopy: true), "late-extras-waiting", "the extra is no longer on the sheet: never paid")
        XCTAssertEqual(
            CanonicalBusinessEngine.timesheetExportStampDecision(
                stored: [:], nextVersionExists: false, weeklyReportOverride: NSNull(), sheetDocId: "timesheet_sam_2026-11-02"
            ),
            "missing"
        )
    }
}
