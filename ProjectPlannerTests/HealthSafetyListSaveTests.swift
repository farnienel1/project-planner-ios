import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK §1 (1.8.0, 1.9.0) `healthSafetyDocumentWriteFields`, `healthSafetySignatureRemovalWrites`: signing, removing
/// and uploading. Before, each wrote whole lists from the phone's copy, so a talk, person, document or
/// signature another device had added since was lost. Expected values checked in node against the packed script.
final class HealthSafetyListSaveTests: XCTestCase {
    /// RULEBOOK 1.190.0 `healthSafetyDocumentSearch`, `healthSafetyCategoryText`: both lists search as on the website.
    func testTheDocumentSearchAndTheCategoryWords() {
        func rams(_ id: String, _ title: String, _ trade: String, _ file: String?) -> HSRamsDocument {
            HSRamsDocument(id: id, title: title, trade: trade, version: 1, status: "current", uploadedAt: Date(), fileURL: nil, fileName: file, reviewDate: nil, attachedDocTitles: [])
        }
        let list = [rams("1", "Roof works", "Roofer", "roof.pdf"), rams("2", "Wiring", "Electrician", nil), rams("3", "Lifting", "Rigger", "ROOF-lift.pdf")]
        XCTAssertEqual(list.matching(" roof ").map(\.id), ["1", "3"], "title and file name, any case, in the list's order")
        XCTAssertEqual(list.matching("electric").map(\.id), ["2"])
        XCTAssertEqual(list.matching("  ").map(\.id), ["1", "2", "3"])
        let permit = HSOtherDocument(id: "9", title: "Permit", trade: nil, category: "site_wide", uploadedAt: Date(), fileURL: nil, fileName: nil, issuableToClient: false)
        XCTAssertEqual([permit].matching("site_w").map(\.id), ["9"])
        XCTAssertTrue([permit].matching("roof").isEmpty)
        XCTAssertEqual(CanonicalBusinessEngine.healthSafetyCategoryText("site_wide"), "Site Wide")
        XCTAssertEqual(CanonicalBusinessEngine.healthSafetyCategoryText("trade"), "Trade")
    }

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
        let talk = try write(.upload(uploadedTalk("U1")), stored)
        XCTAssertEqual(ids(talk, "talks"), ["U1", "X", "-"])
        XCTAssertEqual((rows(talk, "talks")[1]["extra"] as? NSNumber)?.intValue, 7)
        XCTAssertEqual(Set(talk.set.keys), ["talks"])

        let document = HealthSafetyUpload.otherDocument(
            id: "D1", title: "Mine", trade: nil, siteWide: false, issuableToClient: true, fileURL: nil, fileName: nil, now: Date()
        )
        let first = try write(.upload(document), nil)
        XCTAssertEqual(ids(first, "otherDocuments"), ["D1"])
    }

    private func uploadedTalk(_ id: String) -> HealthSafetyUpload {
        .talk(
            id: id, title: "Mine", category: "general", general: true, trades: [], purpose: "", keyPoints: [],
            ownerOrganizationId: nil, fileURL: nil, now: Date()
        )
    }

    /// A new RAMS goes before the stored one, which keeps its exact time. Nobody is asked to sign: that is
    /// `ramsSignatureWrite` (`Rulebook1184Tests`).
    func testUploadingARamsKeepsTheStoredOnes() throws {
        let upload = try write(.upload(.rams(
            id: "R2", title: "New", trade: "General", reviewDate: nil, attachedDocTitles: [], fileURL: nil, fileName: nil, now: Date()
        )), stored)
        XCTAssertEqual(ids(upload, "ramsDocuments"), ["R2", "R1"])
        XCTAssertEqual(rows(upload, "ramsDocuments").last?["uploadedAt"] as? Timestamp, uploadedAt, "the stored time, exactly")
        XCTAssertEqual(Set(upload.set.keys), ["ramsDocuments"])
        XCTAssertTrue(upload.removeFieldPaths.isEmpty)
    }

    /// A transaction runs again when its first save went through and the answer was lost.
    func testTheSameUploadTwiceSavesItOnce() throws {
        var after = stored
        after["talks"] = [["id": "U1", "title": "Mine"] as [String: Any]]
        XCTAssertTrue(try write(.upload(uploadedTalk("u1")), after).isEmpty)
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
        for upload in ["addUploadedTalk", "addRams", "addOtherDoc"] {
            XCTAssertTrue(try body(upload).contains("return await saveUpload(upload,"), upload)
        }
        XCTAssertTrue(try body("saveUpload").contains("saveChange(.upload(upload)"))
        XCTAssertTrue(try body("issueRams").contains("RulebookToolboxChange.ramsSignatures("))
        XCTAssertTrue(try body("removeIssue").contains("saveChange(.removeIssue(issueId: issueId)"))
        XCTAssertTrue(try body("removeRecipient").contains(".removeRecipient(issueId: issueId, userId: recipientId)"))
        XCTAssertTrue(try body("signTalk").contains("saveHealthSafetySignature(signature"))
        XCTAssertTrue(try body("signTalk").contains("saveChange(.issueStatuses"))
        XCTAssertTrue(try body("queueOfflineSignature").contains("saveChange(.issueStatuses"))
        // A signature that is stored is never followed by "not saved".
        XCTAssertTrue(try body("saveChange").contains("if case .issueStatuses = change { return false }"))
        XCTAssertFalse(screen.contains("saveHealthSafetyData("))
    }

    /// RULEBOOK 1.198.0 §1 `HEALTH_SAFETY_PAGE_FULL_MESSAGE`: a refusal because the job's document would be over 1 MiB is
    /// said in plain words, alone; every other refusal keeps its own.
    func testAFullPageIsSaidInPlainWords() throws {
        func refused(_ code: Int, _ message: String, domain: String = FirestoreErrorDomain) -> NSError {
            NSError(domain: domain, code: code, userInfo: [NSLocalizedDescriptionKey: message])
        }
        let invalid = FirestoreErrorCode.invalidArgument.rawValue
        let tooBig = "Document 'organizations/org' cannot be written because its size (1,048,900 bytes) exceeds the maximum allowed size of 1,048,576 bytes."
        XCTAssertEqual(
            HealthSafetyPageFull.text(for: refused(invalid, tooBig)),
            "This job's Health & Safety page is full. Nothing was saved. Please contact support."
        )
        XCTAssertNil(HealthSafetyPageFull.text(for: refused(invalid, "Unsupported field value")))
        XCTAssertNil(HealthSafetyPageFull.text(for: refused(FirestoreErrorCode.permissionDenied.rawValue, "Missing or insufficient permissions.")))
        XCTAssertNil(HealthSafetyPageFull.text(for: refused(invalid, tooBig, domain: "Other")))

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let screen = try String(
            contentsOf: root.appendingPathComponent("Project Planner/Views/ProjectHealthSafetyView.swift"), encoding: .utf8
        )
        // Signing (three ways it can fail), a reminder, a talk or RAMS sent, and every other change.
        XCTAssertEqual(screen.components(separatedBy: "HealthSafetyPageFull.text(for: error)").count - 1, 6)
    }
}
