import XCTest
@testable import Project_Planner

/// RULEBOOK 1.151.0 §8 `timesheetTotalsShown`: what the person sees of their line manager's changes. Owner, 23 Dec:
/// "Includes line manager adjustments" shows only when the total differs.
@MainActor
final class TimesheetTotalsShownTests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_793_620_800)
    private let expenseId = UUID()

    private func shown(labour: Double, expense: Double, decision: TimesheetManagerDecision, signed: Bool = true) throws -> RulebookTimesheetTotalsShown {
        let line = TimesheetPayrollLineItem(
            id: "op-B1-normal", date: day, jobNumber: "100", projectName: "Site", details: "Full day", paidHours: 8,
            payrollBasis: .dayRate, dayRate: 240, hourlyRate: nil, amount: 240, isPayeDay: false, isOvertimeLine: false
        )
        var draft = TimesheetDraft(expenseEntries: [
            TimesheetExpenseEntry(id: expenseId, title: "Fuel", details: "", jobNumber: "100", date: day, amount: 40),
        ])
        if signed {
            draft.managerSignedAt = day
            draft.weeklyReportOverride = TimesheetWeeklyReportOverride(
                approvedAt: day, approvedByUserId: "TEST-manager", approvedByName: "TEST-Manager", selfSigned: false,
                lines: [TimesheetWeeklyReportLabourLine(
                    id: line.id, date: day, jobNumber: "100", projectName: "Site", locationKind: "project", details: "Full day",
                    paidHours: 8, days: 1, amount: labour, isOvertime: false, decision: decision, bookingId: nil,
                    bookingFingerprint: nil, isPayeDay: false, isLeave: false
                )],
                priceWork: [],
                expenses: [TimesheetWeeklyReportMoneyLine(
                    id: WorkDocumentKeys.storedId(for: expenseId), title: "Fuel", details: "", jobNumber: "100", date: day,
                    amount: expense, decision: decision
                )]
            )
        }
        return try XCTUnwrap(TimesheetTotalsSource.shown(lines: [line], draft: draft, decided: signed, managerHasSigned: signed))
    }

    func testAChangedSignedSheetSaysSoAndStrikesTheOldAmount() throws {
        let changed = try shown(labour: 200, expense: 25, decision: .edited)
        XCTAssertEqual(changed.totals.total, 225, accuracy: 0.001)
        XCTAssertEqual(changed.extrasLabel, "Approved extras")
        XCTAssertEqual(changed.extrasWas ?? 0, 40, accuracy: 0.001)
        XCTAssertEqual(changed.note, "Includes line manager adjustments")
    }

    func testAnUnchangedOrUnsignedSheetSaysNothing() throws {
        let approved = try shown(labour: 240, expense: 40, decision: .approved)
        XCTAssertEqual(approved.totals.total, 280, accuracy: 0.001)
        XCTAssertNil(approved.extrasWas)
        XCTAssertNil(approved.note)
        let unsigned = try shown(labour: 240, expense: 40, decision: .pending, signed: false)
        XCTAssertEqual(unsigned.extrasLabel, "Extras (price work & expenses)")
        XCTAssertNil(unsigned.note)
    }
}
