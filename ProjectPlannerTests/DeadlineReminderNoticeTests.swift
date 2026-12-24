import XCTest
@testable import Project_Planner

/// RULEBOOK 1.157.0 §13 `deadlineReminderNotices`: a deadline's reminder and due-morning notices fire at 08:00 on the
/// organisation's day and name that day, whatever clock the phone is on. Expected values checked in node.
@MainActor
final class DeadlineReminderNoticeTests: XCTestCase {
    private func instant(_ iso: String) throws -> Date { try XCTUnwrap(ISO8601DateFormatter().date(from: iso)) }

    private func notices(reminderDaysBefore: Int?, status: String = "notStarted", due: Date?, zone: String = "Europe/London") -> [RulebookDeadlineNotice] {
        CanonicalBusinessEngine.deadlineReminderNotices(
            title: "WC 1st Fix", location: "3rd Floor", status: status, due: due,
            reminderDaysBefore: reminderDaysBefore, jobName: "Carnaby St", timeZone: zone
        )
    }

    func testTheWordsNameTheCompanysDayAndBothFireAtEight() throws {
        // 30 September 2026 in London starts at 23:00 UTC on the 29th: a phone in New York used to write "29 Sep".
        let rows = notices(reminderDaysBefore: 2, due: try instant("2026-09-29T23:00:00Z"))
        XCTAssertEqual(rows, [
            RulebookDeadlineNotice(
                isDue: false, title: "Deadline reminder", message: "Carnaby St · 3rd Floor: WC 1st Fix is due 30 Sept",
                fireAt: try instant("2026-09-28T07:00:00Z")
            ),
            RulebookDeadlineNotice(
                isDue: true, title: "Deadline due today", message: "Carnaby St · 3rd Floor: WC 1st Fix",
                fireAt: try instant("2026-09-30T07:00:00Z")
            ),
        ])
    }

    func testNothingWithoutADueDateOrOnceCompleteAndNoReminderWhenNoneIsSet() throws {
        let due = try instant("2026-09-29T23:00:00Z")
        XCTAssertEqual(notices(reminderDaysBefore: 2, due: nil), [])
        XCTAssertEqual(notices(reminderDaysBefore: 2, status: DLStatus.complete.rawValue, due: due), [])
        XCTAssertEqual(notices(reminderDaysBefore: nil, due: due).map(\.isDue), [true])
    }

    func testAPersonsOtherRecordIsStillThem() {
        var item = DLDeadline(title: "WC 1st Fix", due: Date())
        item.assigneeUserIds = ["OLD-ID"]
        XCTAssertTrue(DeadlineLocalNotifications.isAssigned(item, personIds: ["new-id", "old-id"]))
        XCTAssertFalse(DeadlineLocalNotifications.isAssigned(item, personIds: ["new-id"]))
    }
}
