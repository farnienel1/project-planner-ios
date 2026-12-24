import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.162.0 §39 `toolboxTalkIssueWrite`, `toolboxTalkAddRecipientsWrite`. Before, issuing a talk or sending one
/// to more people wrote the whole lists from the phone's copy, so a talk, person or signature another device had added
/// since was lost. Expected values checked in node against the packed script.
final class ToolboxTalkIssueSaveTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let signedAt = Timestamp(seconds: 1_799_999_999, nanoseconds: 997_123_000)
    private let roster: [[String: Any]] = [
        ["id": "MGR", "email": "m@example.com", "role": "manager", "isActive": true, "passwordSet": true],
        ["id": "ANN", "email": "ann@example.com", "role": "operative", "isActive": true, "passwordSet": true, "formerUserIds": ["ANN-OLD"]],
        ["id": "BO", "email": "bo@example.com", "role": "operative", "isActive": true, "passwordSet": true],
    ]
    private var job: [String: Any] {
        RulebookToolboxChange.job(id: "JOB-1", isSmallWorks: false, siteName: "High Street", roster: roster)
    }

    /// The job as another device left it: a talk of its own, issued to Bo, who has signed.
    private var stored: [String: Any] {
        [
            "talks": [["id": "X", "title": "Mine", "extra": 7] as [String: Any]],
            "issues": [[
                "id": "I0", "projectId": "JOB-1", "talkId": "X", "recipientUserIds": ["BO"], "status": "completed", "note": "kept",
            ] as [String: Any]],
            "signatures": [["id": "S0", "issueId": "I0", "userId": "BO", "status": "signed", "signedAt": signedAt] as [String: Any]],
        ]
    }

    private func rows(_ write: RulebookToolboxWrite, _ field: String) -> [[String: Any]] {
        write.set[field] as? [[String: Any]] ?? []
    }

    private func issue(_ stored: [String: Any]?, to people: [String]) throws -> RulebookToolboxWrite {
        let change = RulebookToolboxChange.issue(
            issueId: "I1",
            talk: ["id": "TBT-001", "title": "Ladders", "updatedAt": Timestamp(date: now)],
            weekCommencing: now,
            recipientUserIds: people,
            issuer: ["id": "MGR"],
            job: job,
            now: now,
            timeZone: "Europe/London"
        )
        return try XCTUnwrap(CanonicalBusinessEngine.toolboxTalkWrite(change, stored: stored))
    }

    private func add(
        _ people: [String], to issueId: String = "I0", earlierTry: ToolboxAddTry? = nil, stored: [String: Any]? = nil
    ) throws -> RulebookToolboxWrite {
        let change = RulebookToolboxChange.addRecipients(
            issueId: issueId, addedUserIds: people, sender: ["id": "MGR"], job: job, now: now, earlierTry: earlierTry
        )
        return try XCTUnwrap(CanonicalBusinessEngine.toolboxTalkWrite(change, stored: stored ?? self.stored))
    }

    func testIssuingKeepsWhatAnotherDeviceStored() throws {
        let write = try issue(stored, to: ["ANN"])
        XCTAssertTrue(write.writes)
        XCTAssertNil(write.refusal)
        XCTAssertEqual(rows(write, "issues").compactMap { $0["id"] as? String }, ["I1", "I0"])
        XCTAssertEqual(rows(write, "issues").last?["note"] as? String, "kept")
        XCTAssertEqual(rows(write, "talks").compactMap { $0["id"] as? String }, ["TBT-001", "X"])
        XCTAssertEqual(rows(write, "signatures").compactMap { $0["userId"] as? String }, ["ANN", "BO"])
        XCTAssertEqual(rows(write, "signatures").last?["signedAt"] as? Timestamp, signedAt, "the stored time, exactly")
        XCTAssertEqual(rows(write, "issues").first?["issuedAt"] as? Timestamp, Timestamp(date: now))
        XCTAssertEqual(rows(write, "issues").first?["status"] as? String, "awaiting")
        XCTAssertNil(rows(write, "issues").first?["publishAt"], "the iPhone issues at once")
    }

    /// One person chosen under two of their ids signs once.
    func testOnePersonUnderTwoIdsIsAskedOnce() throws {
        let write = try issue(nil, to: ["ANN", "ANN-OLD", "BO"])
        XCTAssertEqual(rows(write, "issues").first?["recipientUserIds"] as? [String], ["ANN", "BO"])
        XCTAssertEqual(rows(write, "signatures").count, 2)
    }

    func testAddingPeopleKeepsSignaturesAndTellsOnlyThem() throws {
        let write = try add(["ANN", "BO"])
        XCTAssertEqual(rows(write, "issues").first?["recipientUserIds"] as? [String], ["BO", "ANN"])
        XCTAssertEqual(rows(write, "signatures").map { "\($0["userId"] ?? "") \($0["status"] ?? "")" }, ["ANN pending", "BO signed"])
        XCTAssertEqual(write.notices.map(\.userId), ["ANN"])
    }

    /// 1.166.0: the connection was lost while Ann was being added. She may be on the talk already, and nobody has told her.
    func testATryAgainTellsWhoeverTheLostOnePutOnTheTalk() throws {
        let pressedAt = now.addingTimeInterval(-60)
        let lost = try XCTUnwrap(ToolboxAddTry.kept(nil, at: pressedAt, userIds: ["ANN"], after: URLError(.networkConnectionLost)))
        XCTAssertEqual(lost, ToolboxAddTry(at: pressedAt, userIds: ["ANN"]))

        let neverStored = try add(["ANN"], earlierTry: lost)
        XCTAssertTrue(neverStored.writes)
        XCTAssertEqual(neverStored.notices.map(\.userId), ["ANN"])

        var landed = stored
        var issues = try XCTUnwrap(landed["issues"] as? [[String: Any]])
        issues[0]["recipientUserIds"] = ["BO", "ANN"]
        landed["issues"] = issues
        let already = try add(["ANN"], earlierTry: lost, stored: landed)
        XCTAssertFalse(already.writes, "she is on it")
        XCTAssertEqual(already.notices.map(\.userId), ["ANN"])
        XCTAssertEqual(try add(["ANN"], stored: landed).notices.map(\.userId), [], "somebody else put her on it")

        // A second lost try keeps the first one's time and everyone tried; a refusal is an answer.
        let unavailable = NSError(domain: "FIRFirestoreErrorDomain", code: 14)
        XCTAssertEqual(
            ToolboxAddTry.kept(lost, at: now, userIds: ["ANN", "BO"], after: unavailable),
            ToolboxAddTry(at: pressedAt, userIds: ["ANN", "BO"])
        )
        XCTAssertNil(ToolboxAddTry.kept(nil, at: now, userIds: ["ANN"], after: NSError(domain: "FIRFirestoreErrorDomain", code: 7)))
    }

    func testNothingIsWrittenForNobodyNewOrADeletedTalk() throws {
        let nobody = try add(["BO"])
        XCTAssertFalse(nobody.writes)
        XCTAssertNil(nobody.refusal)

        let deleted = try add(["ANN"], to: "GONE")
        XCTAssertFalse(deleted.writes)
        XCTAssertEqual(deleted.refusal, "missingIssue")
        XCTAssertEqual(deleted.message, "This was deleted on another device.")
    }
}
