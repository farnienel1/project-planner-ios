import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.152.0 §39 `toolboxTalkReminder` (P472). Before, Remind wrote each person's whole signature entry as
/// "pending" from the sender's copy, so somebody who had signed since then could lose their signature, image and time.
/// Expected values checked in node against the packed script.
final class ToolboxTalkReminderTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let roster: [[String: Any]] = [
        ["id": "MGR", "email": "mgr@example.com", "role": "manager", "isActive": true, "passwordSet": true],
        ["id": "ANN", "email": "ann@example.com", "role": "operative", "isActive": true, "passwordSet": true, "formerUserIds": ["ANN-OLD"]],
        ["id": "BO", "email": "bo@example.com", "role": "operative", "isActive": true, "passwordSet": true],
    ]

    private func reminder(_ rows: [(user: String, status: String)], publishAt: Date? = nil) throws -> RulebookToolboxReminder {
        try XCTUnwrap(CanonicalBusinessEngine.toolboxTalkReminder(
            issueId: "I1",
            publishAt: publishAt,
            signatures: rows.map { (id: "S-\($0.user)", issueId: "I1", userId: $0.user, status: $0.status) },
            talkTitle: "Ladders",
            sender: ["id": "MGR"],
            roster: roster,
            jobId: "JOB-1",
            isSmallWorks: false,
            now: now
        ))
    }

    func testAStampNeverTouchesTheSignature() throws {
        let answer = try reminder([("ANN", "pending"), ("BO", "signed")])
        XCTAssertEqual(answer.pendingUserIds, ["ANN"])
        XCTAssertEqual(Set(answer.fieldWrites.map { $0.path[2] }), ["id", "issueId", "userId", "reminderSentAt"])
        XCTAssertTrue(answer.fieldWrites.allSatisfy { $0.path[0] == "signatureRecords" })
        XCTAssertEqual(answer.fieldWrites.first { $0.path[2] == "reminderSentAt" }?.value as? Timestamp, Timestamp(date: now))
        XCTAssertEqual(answer.arrayRows.first?["reminderSentAt"] as? Timestamp, Timestamp(date: now))

        let update = FirebaseBackend.toolboxReminderUpdate(answer, userId: "MGR")
        XCTAssertNotNil(update["signatures"])
        XCTAssertNil(update["signatureRecords"], "never the whole map")
        XCTAssertEqual(update.keys.filter { $0 is FieldPath }.count, 4)
    }

    /// The iPhone's words, one notice each, never the sender.
    func testNotices() throws {
        let answer = try reminder([("ANN", "pending"), ("MGR", "pending")])
        XCTAssertEqual(answer.pendingUserIds, ["ANN", "MGR"])
        XCTAssertEqual(answer.notices.map(\.userId), ["ANN"])
        XCTAssertEqual(answer.notices.first?.title, "Toolbox Talk Reminder")
        XCTAssertEqual(answer.notices.first?.message, "Ladders is still awaiting your signature.")
        XCTAssertEqual(answer.notices.first?.relatedId, "JOB-1")
    }

    func testSignedUnderAnotherOfTheirIdsIsNotChased() throws {
        XCTAssertEqual(try reminder([("ANN", "pending"), ("ANN-OLD", "signed")]).pendingUserIds, [])
    }

    func testNobodyIsRemindedOfAScheduledTalk() throws {
        XCTAssertEqual(try reminder([("ANN", "pending")], publishAt: now.addingTimeInterval(60)).pendingUserIds, [])
    }

    func testTheTalksName() {
        func title(_ talks: [(id: String, title: String)], rams: String? = nil) -> String? {
            CanonicalBusinessEngine.toolboxReminderTalkTitle(
                talkId: "T1", ramsDocumentId: rams, talks: talks, ramsDocuments: [(id: "R1", title: "Roof RAMS")]
            )
        }
        XCTAssertEqual(title([(id: "T1", title: "Ladders")]), "Ladders")
        XCTAssertEqual(title([], rams: "R1"), "Roof RAMS")
        XCTAssertEqual(title([]), "H&S sign-off")
    }
}
