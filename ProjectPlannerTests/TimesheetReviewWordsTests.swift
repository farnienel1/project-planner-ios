import XCTest
@testable import Project_Planner

/// RULEBOOK 1.190.0 §8 and §13 on iOS (owner 26 Dec): the review box, the export message, the line manager adjustments and the
/// notices about something declined. Expected words were read in node from the packed script.
@MainActor
final class TimesheetReviewWordsTests: XCTestCase {
    override func setUp() async throws {
        OrganizationRulebookContext.update(from: nil) // Europe/London and GBP, whatever another test left open
    }

    private func user(_ id: String, _ firstName: String, admin: Bool = false, manager: Bool = false, selfSign: Bool = false, managers: [String] = []) -> AppUser {
        AppUser(
            id: id, email: "\(id.lowercased())@site.example", organizationId: "TEST-ORG-A", role: admin ? .admin : manager ? .manager : .operative,
            firstName: firstName, surname: "Lee", passwordSet: true,
            permissions: UserPermissions(
                adminAccess: admin, manager: manager, operativeMode: !admin && !manager, timesheetSelfSign: selfSign
            ),
            assignedManagerUserIds: managers
        )
    }

    private func expense(
        _ title: String, _ amount: Double, id: UUID = UUID(), _ decision: TimesheetManagerDecision = .approved, revised: Double? = nil
    ) -> TimesheetExpenseEntry {
        TimesheetExpenseEntry(
            id: id, title: title, details: "", jobNumber: "", date: Date(timeIntervalSince1970: 1_796_472_000), amount: amount,
            receiptName: nil, managerDecision: decision, managerRevisedAmount: revised
        )
    }

    // MARK: The amount typed in a review

    func testAnEmptyOrTooLargeReviewAmountSaysWhy() {
        func typed(_ text: String) -> RulebookTypedMoney { CanonicalBusinessEngine.timesheetReviewAmountTyped(text) }
        XCTAssertEqual(typed(""), RulebookTypedMoney(amount: nil, error: "Enter an amount of 0 or more."))
        XCTAssertEqual(typed("99999999999"), RulebookTypedMoney(amount: nil, error: "Enter an amount of 10,000,000 or less."))
        XCTAssertEqual(typed("0"), RulebookTypedMoney(amount: 0, error: nil))
        XCTAssertEqual(typed("1,250.50").amount, 1250.5)
    }

    // MARK: What an export left out

    func testTheExportSaysWhatWasLeftOutAndWhy() {
        XCTAssertEqual(TimesheetExportMessages.skipLines(notSigned: ["Ann", "Bo"], missing: ["Sam"]), [
            "Not exported: no longer signed (Ann, Bo).", "Not exported: the timesheet is no longer there (Sam).",
        ])
        XCTAssertEqual(TimesheetExportMessages.skipLines(notSigned: [], missing: []), [])
        let message = TimesheetExportMessages.summaryMessage(
            stamped: ["Ada"], notSent: [], emailProblem: nil, recipientEmail: nil, sentCount: 1, backupSkipped: [], skipped: [],
            stampError: nil, taxNumbersUnread: ["Ada"]
        )
        XCTAssertEqual(message, "1 exported. Tax numbers could not be read, so the PDF is without them: Ada.")
    }

    // MARK: Line manager adjustments

    func testTheAdjustmentsAreTheEntriesThenTheDays() throws {
        let day = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-11-23"))
        func line(_ id: String) -> TimesheetPayrollLineItem {
            TimesheetPayrollLineItem(
                id: id, date: day, jobNumber: "J-1042", projectName: "Station Road", details: "07:00–16:00", paidHours: 8.5,
                payrollBasis: .dayRate, dayRate: 255, hourlyRate: nil, amount: 255, isPayeDay: false, isOvertimeLine: false
            )
        }
        var draft = TimesheetDraft()
        draft.expenseEntries = [expense("Parking", 12, .declined), expense("Fuel", 5)]
        draft.payrollLineReviews = [
            "L1": TimesheetPayrollLineReview(decision: .edited, revisedAmount: 200),
            "L2": TimesheetPayrollLineReview(decision: .declined),
            "GONE": TimesheetPayrollLineReview(decision: .declined),
        ]
        XCTAssertEqual(TimesheetDraftAdjustments.adjustmentRows(draft: draft, lines: [line("L1"), line("L2")]), [
            TimesheetAdjustmentRow(title: "Expense: Parking", decision: "declined", detail: nil),
            TimesheetAdjustmentRow(title: "Day adjusted · Mon 23 Nov · J-1042 · Station Road", decision: "edited", detail: "£255.00 → £200.00"),
            TimesheetAdjustmentRow(title: "Day removed · Mon 23 Nov · J-1042 · Station Road", decision: "declined", detail: nil),
        ])
        XCTAssertEqual(TimesheetDraftAdjustments.managerAdjustmentCount(draft: draft, lines: [line("L1"), line("L2")]), 3)
    }

    // MARK: Something declined, added again or changed

    private func notices(_ person: AppUser, _ before: [TimesheetExpenseEntry], _ after: [TimesheetExpenseEntry], roster: [AppUser]) throws -> [RulebookTimesheetSignedNotice] {
        var had = TimesheetDraft(), has = TimesheetDraft()
        had.expenseEntries = before
        has.expenseEntries = after
        return TimesheetSignatureNotices.declinedEntryNotices(
            subject: person, before: had, after: has, weekStart: try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-12-01")),
            currency: "GBP", roster: RulebookPeople.roster(roster)
        )
    }

    func testAnItemLikeADeclinedOneTellsTheLineManager() throws {
        let sam = user("U-SAM", "Sam", managers: ["U-ANN"]), ann = user("U-ANN", "Ann", manager: true), bob = user("U-BOB", "Bob", admin: true)
        let rows = try notices(sam, [expense("Parking", 12, .declined)], [expense("parking ", 12)], roster: [sam, ann, bob])
        XCTAssertEqual(rows.map(\.userId), ["U-ANN"])
        XCTAssertEqual(rows.first?.title, "Check a new timesheet item")
        XCTAssertEqual(
            rows.first?.message,
            "Sam Lee added an expense like one that was declined and deleted: parking, £12.00. Check it before you sign."
        )
        XCTAssertEqual(rows.first?.deepLinkUserId, "U-SAM")
        XCTAssertNotNil(rows.first.flatMap { UUID(uuidString: $0.id) })
        // Another amount, or nothing declined: nobody is told.
        XCTAssertEqual(try notices(sam, [expense("Parking", 12, .declined)], [expense("Parking", 13)], roster: [sam, ann]), [])
        XCTAssertEqual(try notices(sam, [expense("Parking", 12)], [expense("Parking", 12)], roster: [sam, ann]), [])
    }

    func testASelfSignedPersonsChangeToSomethingDeclinedTellsTheAdmins() throws {
        let sam = user("U-SAM", "Sam", admin: true, selfSign: true), ann = user("U-ANN", "Ann", admin: true), id = UUID()
        let rows = try notices(
            sam, [expense("Parking", 12, id: id, .declined)], [expense("Parking", 14, id: id, .pending, revised: 0)], roster: [sam, ann]
        )
        XCTAssertEqual(rows.map(\.userId), ["U-ANN"])
        XCTAssertEqual(rows.first?.title, "Timesheet item to approve")
        XCTAssertEqual(
            rows.first?.message, "Sam Lee changed an expense that was declined: Parking, £14.00. It pays nothing until an admin approves it."
        )
    }
}
