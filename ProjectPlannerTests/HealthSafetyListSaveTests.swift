import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK §1 (1.8.0, 1.9.0) `healthSafetyDocumentWriteFields`, `healthSafetySignatureRemovalWrites`: signing, removing,
/// uploading and sending RAMS. Before, each wrote whole lists from the phone's copy, so a talk, person, document or
/// signature another device had added since was lost. Expected values checked in node against the packed script.
final class HealthSafetyListSaveTests: XCTestCase {
    private let uploadedAt = Timestamp(seconds: 1_799_000_000, nanoseconds: 997_123_000)

    /// The job as another device left it: Ann has signed I0, and talk I1 has just been sent to Cy.
    private var stored: [String: Any] {
        [
            "talks": [["id": "X", "title": "Ladders", "extra": 7] as [String: Any], ["kind": "no id"] as [String: Any]],
            "issues": [
                ["id": "I1", "talkId": "X", "recipientUserIds": ["CY"], "status": "awaiting"] as [String: Any],
                ["id": "I0", "talkId": "X", "recipientUserIds": ["ANN", "BO"], "status": "awaiting", "note": "kept"] as [String: Any],
            ],
            "signatures": [
                ["id": "S1", "issueId": "I0", "userId": "ANN", "status": "pending"] as [String: Any],
                ["id": "S2", "issueId": "I0", "userId": "BO", "status": "pending"] as [String: Any],
                ["id": "S3", "issueId": "I1", "userId": "CY", "status": "pending"] as [String: Any],
            ],
            "signatureRecords": [
                "i0__ann": ["id": "S1", "issueId": "I0", "userId": "ANN", "status": "signed"] as [String: Any],
            ] as [String: Any],
            "ramsDocuments": [["id": "R1", "title": "Roof", "uploadedAt": uploadedAt, "extra": 1] as [String: Any]],
            "futureField": 5,
        ]
    }

    private func write(
        _ change: HealthSafetyListChange,
        _ document: [String: Any]?,
        olderCopies: [[String: Any]] = []
    ) throws -> HealthSafetyListWrite {
        try XCTUnwrap(CanonicalBusinessEngine.healthSafetyListWrite(change, stored: document, olderCopies: olderCopies))
    }

    private func rows(_ write: HealthSafetyListWrite, _ field: String) -> [[String: Any]] {
        write.set[field] as? [[String: Any]] ?? []
    }

    private func ids(_ write: HealthSafetyListWrite, _ field: String) -> [String] {
        rows(write, field).map { ($0["id"] as? String) ?? "-" }
    }

    /// Bo is the last to sign I0: only the statuses are saved, and the talk just sent to Cy stays.
    func testSigningSavesTheStatusAndKeepsATalkSentMeanwhile() throws {
        var document = stored
        document["signatureRecords"] = [
            "i0__ann": ["issueId": "I0", "userId": "ANN", "status": "signed"] as [String: Any],
            "i0__bo": ["issueId": "I0", "userId": "BO", "status": "signed"] as [String: Any],
        ] as [String: Any]
        let result = try write(.issueStatuses, document)
        XCTAssertEqual(Set(result.set.keys), ["issues"])
        XCTAssertEqual(ids(result, "issues"), ["I1", "I0"])
        XCTAssertEqual(rows(result, "issues").map { $0["status"] as? String }, ["awaiting", "completed"])
        XCTAssertEqual(rows(result, "issues").last?["note"] as? String, "kept")

        XCTAssertTrue(try write(.issueStatuses, stored).isEmpty, "Bo has still to sign: nothing changes")
    }

    /// A signature that only an older copy of the document holds still counts.
    func testAnOlderCopysSignatureCounts() throws {
        let older: [String: Any] = [
            "signatures": [["id": "S9", "issueId": "I0", "userId": "bo", "status": "signed"] as [String: Any]],
        ]
        let result = try write(.issueStatuses, stored, olderCopies: [older])
        XCTAssertEqual(rows(result, "issues").map { $0["status"] as? String }, ["awaiting", "completed"])
    }

    func testRemovingATalkTakesOnlyItsOwnSignatures() throws {
        let result = try write(.removeIssue(issueId: "I0"), stored)
        XCTAssertEqual(ids(result, "issues"), ["I1"])
        XCTAssertEqual(ids(result, "signatures"), ["S3"])
        XCTAssertEqual(result.removeFieldPaths, [["signatureRecords", "i0__ann"]])
        XCTAssertEqual(Set(result.set.keys), ["issues", "signatures"])

        var last = stored
        last["issues"] = [["id": "I0", "recipientUserIds": ["ANN"], "status": "awaiting"] as [String: Any]]
        let emptied = try write(.removeIssue(issueId: "i0"), last)
        XCTAssertEqual((emptied.set["issues"] as? [Any])?.count, 0, "the last one can be removed")
    }

    /// Bo goes, Ann's signature stays, and the talk is complete because everybody left on it has signed.
    func testRemovingAPersonKeepsEverybodyElse() throws {
        let result = try write(.removeRecipient(issueId: "I0", userId: "BO"), stored)
        XCTAssertEqual(ids(result, "issues"), ["I1", "I0"])
        XCTAssertEqual(rows(result, "issues").last?["recipientUserIds"] as? [String], ["ANN"])
        XCTAssertEqual(rows(result, "issues").last?["status"] as? String, "completed")
        XCTAssertEqual(ids(result, "signatures"), ["S1", "S3"])
        XCTAssertTrue(result.removeFieldPaths.isEmpty, "Bo has no signature entry of his own")
    }

    func testUploadingKeepsWhatSomebodyElseUploaded() throws {
        let talk = try write(.adding(["talks": [["id": "U1", "title": "Mine"]]]), stored)
        XCTAssertEqual(ids(talk, "talks"), ["U1", "X", "-"])
        XCTAssertEqual((rows(talk, "talks")[1]["extra"] as? NSNumber)?.intValue, 7)
        XCTAssertEqual(Set(talk.set.keys), ["talks"])

        let first = try write(.adding(["otherDocuments": [["id": "D1", "title": "Mine"]]]), nil)
        XCTAssertEqual(ids(first, "otherDocuments"), ["D1"])
    }

    /// The first send of a RAMS: its row stays as stored with its exact time, and Ann's signature entry is not touched.
    func testSendingRamsKeepsTalksAndSignatures() throws {
        let change = HealthSafetyListChange.adding([
            "ramsDocuments": [["id": "R1", "title": "Old title"]],
            "issues": [["id": "IR", "ramsDocumentId": "R1", "recipientUserIds": ["BO"], "status": "awaiting"]],
            "signatures": [["id": "SR", "issueId": "IR", "userId": "BO", "status": "pending"]],
        ])
        let result = try write(change, stored)
        XCTAssertEqual(Set(result.set.keys), ["issues", "signatures"], "R1 is already stored")
        XCTAssertEqual(ids(result, "issues"), ["IR", "I1", "I0"])
        XCTAssertEqual(ids(result, "signatures"), ["SR", "S1", "S2", "S3"])
        XCTAssertTrue(result.removeFieldPaths.isEmpty)

        let upload = try write(.adding(["ramsDocuments": [["id": "R2", "title": "New"]]]), stored)
        XCTAssertEqual(ids(upload, "ramsDocuments"), ["R2", "R1"])
        XCTAssertEqual(rows(upload, "ramsDocuments").last?["uploadedAt"] as? Timestamp, uploadedAt, "the stored time, exactly")
    }

    /// A transaction runs again when its first save went through and the answer was lost.
    func testTheSameAddTwiceSavesItOnce() throws {
        var after = stored
        after["talks"] = [["id": "U1", "title": "Mine"] as [String: Any]]
        XCTAssertTrue(try write(.adding(["talks": [["id": "u1", "title": "Mine"]]]), after).isEmpty)
    }

    /// Each press on the screen sends its own change; none sends the phone's lists.
    func testEveryPressOnTheScreenSendsOnlyItsOwnChange() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let screen = try String(
            contentsOf: root.appendingPathComponent("Project Planner/Views/ProjectHealthSafetyView.swift"), encoding: .utf8
        )
        func body(_ name: String) throws -> String {
            let start = try XCTUnwrap(screen.range(of: "func \(name)("), "func \(name) not found")
            let rest = screen[start.upperBound...]
            let ends = ["\n    func ", "\n    private func ", "\n    @discardableResult"].compactMap { rest.range(of: $0)?.lowerBound }
            return String(rest[..<(ends.min() ?? rest.endIndex)])
        }
        XCTAssertTrue(try body("addUploadedTalk").contains(".adding([\"talks\": [firebaseBackend.hsTalkMap(talk)]])"))
        XCTAssertTrue(try body("addOtherDoc").contains(".adding([\"otherDocuments\": [firebaseBackend.hsOtherDocMap(doc)]])"))
        XCTAssertTrue(try body("issueRams").contains("\"issues\": [firebaseBackend.hsIssueMap(issue, jobId: project.documentId)]"))
        XCTAssertTrue(try body("removeIssue").contains("saveChange(.removeIssue(issueId: issueId)"))
        XCTAssertTrue(try body("removeRecipient").contains(".removeRecipient(issueId: issueId, userId: recipientId)"))
        XCTAssertTrue(try body("signTalk").contains("saveHealthSafetySignature(signature"))
        XCTAssertTrue(try body("signTalk").contains("saveChange(.issueStatuses"))
        XCTAssertTrue(try body("queueOfflineSignature").contains("saveChange(.issueStatuses"))
        // A signature that is stored is never followed by "not saved".
        XCTAssertTrue(try body("saveChange").contains("if case .issueStatuses = change { return false }"))
        XCTAssertFalse(screen.contains("saveHealthSafetyData("))
    }
}
