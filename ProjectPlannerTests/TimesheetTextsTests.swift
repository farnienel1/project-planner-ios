import XCTest
@testable import Project_Planner

/// Words and figures that were moved from a Swift copy to the rulebook: each reads exactly as it did.
@MainActor
final class TimesheetTextsTests: XCTestCase {
    private let sam: [String: Any] = ["id": "sam", "firstName": "Sam", "surname": "Lee", "email": "sam@example.com"]

    func testNoticesNameThePersonAsBefore() {
        let submitted = CanonicalBusinessEngine.timesheetSubmittedNoticeText(
            subject: sam, recipientId: "mia", periodStartDayKey: "2026-11-16"
        )
        XCTAssertEqual(submitted?.title, "Timesheet needs sign-off")
        XCTAssertEqual(submitted?.message, "Sam Lee submitted a timesheet that needs your signature.")

        func hours(removed: Bool, job: String) -> String? {
            CanonicalBusinessEngine.bookingHoursChangedNoticeText(
                owner: sam, bookingId: "b1", dayKey: "2026-11-16", jobNumber: job, removed: removed
            )?.message
        }
        XCTAssertEqual(hours(removed: false, job: "J-10"), "Sam Lee changed the hours of their booking on 2026-11-16 (J-10).")
        XCTAssertEqual(hours(removed: true, job: ""), "Sam Lee removed their booking on 2026-11-16 (overtime not worked).")
    }

    func testALineShowsTheOldAmountOnlyWhenTheDecisionChangedIt() {
        func shown(_ amount: Double, _ paid: Double, _ decision: TimesheetManagerDecision, _ apply: Bool) -> [Double?] {
            let line = CanonicalBusinessEngine.timesheetLineAmountShown(
                amount: amount, paidAmount: paid, decision: decision.rawValue, decisionsApply: apply
            )
            return [line.amount, line.was]
        }
        XCTAssertEqual(shown(40, 25, .edited, true), [25, 40])
        XCTAssertEqual(shown(40, 0, .declined, true), [0, 40])
        XCTAssertEqual(shown(40, 40, .edited, true), [40, nil])
        XCTAssertEqual(shown(40, 25, .edited, false), [40, nil])
        XCTAssertEqual(shown(40, 40, .approved, true), [40, nil])
    }

    func testClaimWords() {
        XCTAssertEqual(CanonicalBusinessEngine.claimEvidenceHeadingText(isExpense: true), "Evidence (at least one)")
        XCTAssertEqual(CanonicalBusinessEngine.claimEvidenceHeadingText(isExpense: false), "Evidence (optional)")
        XCTAssertEqual(CanonicalBusinessEngine.payeClaimEvidencePagesText(1), "The file's page follows.")
        XCTAssertEqual(CanonicalBusinessEngine.payeClaimEvidencePagesText(3), "The file's 3 pages follow.")
        XCTAssertEqual(
            CanonicalBusinessEngine.payeClaimReportNotice(pdfMade: true, notDrawn: 0),
            "Report ready. Send it to payroll yourself."
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.payeClaimReportNotice(pdfMade: false, notDrawn: 0),
            CanonicalBusinessEngine.payeClaimReportPDFFailedMessage
        )
    }
}
