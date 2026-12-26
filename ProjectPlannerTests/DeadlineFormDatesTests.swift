import XCTest
@testable import Project_Planner

/// Points 49 and 101: the dates of the New / Edit deadline form are refused by the same rule as on the website
/// (`deadlineFormSave`).
@MainActor
final class DeadlineFormDatesTests: XCTestCase {
    private func error(start: String?, due: String?, existing: DLDeadline? = nil) -> String? {
        CanonicalBusinessEngine.deadlineFormError(
            existing: existing?.saveDocument, title: "Second fix", startDayKey: start, dueDayKey: due
        )
    }

    func testADueDateBeforeTheStartIsRefused() {
        XCTAssertEqual(error(start: "2026-03-30", due: "2026-03-27"), "The due date is before the start date.")
        XCTAssertNil(error(start: "2026-03-27", due: "2026-03-27"), "both on one day")
        XCTAssertNil(error(start: "2026-03-27", due: "2026-03-30"))
        XCTAssertNil(error(start: nil, due: "2026-03-27"), "no start date")
    }

    func testAnEditIsCheckedToo() {
        let stored = DLDeadline(title: "Second fix", due: Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertEqual(error(start: "2026-03-30", due: "2026-03-27", existing: stored), "The due date is before the start date.")
        XCTAssertNil(error(start: "2026-03-27", due: "2026-03-30", existing: stored))
    }
}
