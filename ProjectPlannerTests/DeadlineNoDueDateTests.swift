import XCTest
@testable import Project_Planner

/// RULEBOOK 1.164.0 §23 (owner 24 Dec): a deadline stored with no due date says "No due date", is under Later, last,
/// and off the timeline, and a save keeps it with none. Before, the moment of loading was filled in, so it read "Due
/// today" every day and the next save stored that moment.
@MainActor
final class DeadlineNoDueDateTests: XCTestCase {
    private let docId = "deadlines_projects_JOB-1"
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func undated(_ title: String = "Handover") throws -> DLDeadline {
        let raw: [String: Any] = [
            "id": UUID().uuidString, "title": title, "due": NSNull(), "status": "inProgress", "progress": 0.2,
            "history": [["id": UUID().uuidString, "at": 1_799_000_000_000.0, "author": "Dan", "type": "created", "due": NSNull()] as [String: Any]],
        ]
        let items = FirebaseBackend.deadlines(fromDocument: docId, data: ["items": [raw]], projectKey: "JOB-1")
        return try XCTUnwrap(items?.first)
    }

    func testReadsAndSavesAsNoDueDate() throws {
        var item = try undated()
        XCTAssertNil(item.due)
        XCTAssertEqual(item.history.map(\.line), ["Created"])

        item.progress = 0.5
        let map = try XCTUnwrap(CanonicalBusinessEngine.deadlineItemWriteFields(item.saveDocument))
        let saved = try XCTUnwrap(FirebaseBackend.deadlines(fromDocument: docId, data: ["items": [map]], projectKey: "JOB-1")?.first)
        XCTAssertNil(saved.due, "a save never fills a due date in")
        XCTAssertEqual(saved.progress, 0.5)
        XCTAssertEqual(saved.history.map(\.line), ["Created"])

        let onDevice = OfflineDeadlineCodec.items(from: OfflineDeadlineCodec.records(from: [item]))
        XCTAssertNil(onDevice.first?.due)
        XCTAssertEqual(onDevice.first?.history.map(\.line), ["Created"])
    }

    func testWordsOrderTimelineAndReminders() throws {
        let item = try undated()
        XCTAssertEqual(item.display(now: now).dueText, "No due date")
        XCTAssertEqual(item.display(now: now).group, "later")
        XCTAssertEqual(item.urgencyPhrase(now: now), "No due date")
        XCTAssertEqual(item.movedNote, "")
        XCTAssertNil(DeadlineLocalNotifications.reminderFireDate(for: item))
        XCTAssertNil(DeadlineLocalNotifications.dueFireDate(for: item))

        let dated = DLDeadline(title: "Snagging", due: now.addingTimeInterval(40 * 86_400))
        let store = DLStore(items: [item, dated])
        store.now = now
        XCTAssertEqual(store.groups().map(\.id), ["later"])
        XCTAssertEqual(store.groups().first?.items.map(\.title), ["Snagging", "Handover"], "no due date goes last")
        XCTAssertEqual(store.timeline()?.rows.map(\.item.title), ["Snagging"])
    }

    /// Point 101: the Due box of Edit deadline is empty until a date is put in, and what the box shows is what is saved.
    func testTheEditFormKeepsItWithoutADateUntilOneIsPutIn() throws {
        let item = try undated()
        XCTAssertNil(DLEditDeadlineScreen.dueToSave(existing: item, shown: now, picked: false), "the box is empty")
        XCTAssertEqual(DLEditDeadlineScreen.dueToSave(existing: item, shown: now, picked: true), now)
        let dated = DLDeadline(title: "Snagging", due: now)
        XCTAssertEqual(DLEditDeadlineScreen.dueToSave(existing: dated, shown: now, picked: false), now)
        XCTAssertEqual(DLEditDeadlineScreen.dueToSave(existing: nil, shown: now, picked: false), now, "a new deadline has one")
    }

    func testRescheduleSetsTheFirstDueDate() throws {
        let item = try undated()
        let store = DLStore(items: [item])
        store.reschedule(item, to: now, reason: "Materials", author: "Dan")
        let moved = try XCTUnwrap(store.items.first)
        XCTAssertEqual(moved.due, now)
        XCTAssertNil(moved.originalDue, "it had no first due date to move from")
        XCTAssertEqual(moved.history.first?.kind, .rescheduled(from: nil, to: now, reason: "Materials"))
        XCTAssertEqual(moved.history.first?.line, "Moved → \(DLFormat.day(now)) · Materials")
    }
}
