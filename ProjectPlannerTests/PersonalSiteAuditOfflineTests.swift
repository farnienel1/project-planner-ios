import UIKit
import XCTest
@testable import Project_Planner

/// Point 64: a personal site audit made with no signal waits on the phone and is sent as the person who made it.
@MainActor
final class PersonalSiteAuditOfflineTests: XCTestCase {
    private func audit(owner: String = "TEST-sam", imagePath: String? = nil) -> PendingPersonalSiteAudit {
        PendingPersonalSiteAudit(
            id: UUID(), organizationId: "TEST-org", ownerUserId: owner, jobNumber: "J-1", jobName: "TEST Flats",
            type: "General", customTitle: "", date: "2026-12-26", authorName: "TEST Sam",
            items: [.init(id: "TEST-item", title: "Wall", location: "", comments: "", takenAtMs: 1_000, imagePath: imagePath)],
            createdAtMs: 1_800_000_000_000
        )
    }

    private func folder(_ id: UUID) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PersonalSiteAuditPending", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private var signedIn: (() -> String?)?

    override func setUp() async throws {
        signedIn = SiteAuditOfflineStore.signedInUserId
    }

    override func tearDown() async throws {
        SiteAuditOfflineStore.shared.clearAll()
        if let signedIn { SiteAuditOfflineStore.signedInUserId = signedIn }
    }

    func testTheKeptAuditIsTheOneTheRulebookSaves() throws {
        let path = try XCTUnwrap(CanonicalBusinessEngine.callJSON("siteAuditPhotoObjectPath", arguments: [[
            "kind": "personal", "organizationId": "TEST-org", "userId": "TEST-sam", "auditId": "TEST-audit",
            "createdAtMs": 1_000, "index": 0, "extension": "jpg",
        ] as [String: Any]]) as? String)
        let kept = audit(imagePath: path)
        let read = try JSONDecoder().decode(PendingPersonalSiteAudit.self, from: JSONEncoder().encode(kept))
        XCTAssertEqual(read.id, kept.id)
        XCTAssertNil(CanonicalBusinessEngine.personalSiteAuditValidationError(
            draft: read.draft, organizationId: "TEST-org", ownerUserId: "TEST-sam"
        ))
        let fields = try XCTUnwrap(CanonicalBusinessEngine.personalSiteAuditWriteFields(
            ownerUserId: read.ownerUserId, draft: read.draft, organizationId: read.organizationId
        ))
        XCTAssertEqual(fields["ownerUserId"] as? String, "TEST-sam")
        XCTAssertEqual(fields["jobName"] as? String, "TEST Flats")
        XCTAssertEqual(fields["date"] as? String, "2026-12-26")
        XCTAssertEqual((fields["items"] as? [[String: Any]])?.first?["imagePath"] as? String, path)
        XCTAssertTrue(read.title.contains("TEST Flats"))
    }

    func testItWaitsForItsOwnerOnlyAndSurvivesAForcedSignOut() async throws {
        let queue = SiteAuditOfflineStore.shared
        queue.clearAll()
        SiteAuditOfflineStore.signedInUserId = { "TEST-sam" }
        let mine = audit()
        try await queue.enqueuePersonal(mine, photos: [Data([1, 2, 3])])
        XCTAssertEqual(queue.waitingPersonal.map(\.id), [mine.id])
        XCTAssertEqual(queue.pendingCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder(mine.id).appendingPathComponent("0.jpg").path))

        SiteAuditOfflineStore.signedInUserId = { "TEST-kim" }
        XCTAssertTrue(queue.waitingPersonal.isEmpty, "never shown to, or counted for, somebody else")
        XCTAssertEqual(queue.pendingCount, 0)

        queue.clearAll(keepPersonalAudits: true, ofUserId: "TEST-sam")
        SiteAuditOfflineStore.signedInUserId = { "TEST-sam" }
        XCTAssertEqual(queue.waitingPersonal.map(\.id), [mine.id], "a forced sign-out keeps it")

        queue.clearAll(keepPersonalAudits: false, ofUserId: "TEST-kim")
        XCTAssertEqual(queue.waitingPersonal.map(\.id), [mine.id], "somebody else's sign-out keeps it")
        queue.clearAll(keepPersonalAudits: false, ofUserId: "TEST-sam")
        XCTAssertTrue(queue.pendingPersonal.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder(mine.id).path))
    }

    func testASaveTheServerDidNotAnswerWaitsUnderTheSameIdAndIsListedOnce() async throws {
        let queue = SiteAuditOfflineStore.shared
        queue.clearAll()
        SiteAuditOfflineStore.signedInUserId = { "TEST-sam" }
        let mine = audit(imagePath: "TEST-path")
        try await queue.enqueuePersonal(mine, photos: [Data([1])])

        queue.recordPersonalFailure(id: mine.id, error: FirestoreWriteAck.TimedOut(), countsAsAttempt: true)
        let kept = try XCTUnwrap(queue.pendingPersonal.first)
        XCTAssertEqual(kept.id, mine.id)
        XCTAssertEqual(kept.saveUnanswered, true, "its photos stay: the save can still arrive")
        XCTAssertEqual(kept.attemptCount, 0)
        XCTAssertNil(kept.lastError, "no answer is not a refusal")

        XCTAssertEqual(queue.waitingPersonalToList(organizationId: "TEST-org", listedIds: []).map(\.id), [mine.id])
        XCTAssertTrue(queue.waitingPersonalToList(organizationId: "TEST-org", listedIds: [mine.id.uuidString]).isEmpty)
        XCTAssertTrue(queue.waitingPersonalToList(organizationId: "TEST-other", listedIds: []).isEmpty)
    }

    func testARefusedAuditKeepsItsReason() async throws {
        let queue = SiteAuditOfflineStore.shared
        queue.clearAll()
        SiteAuditOfflineStore.signedInUserId = { "TEST-sam" }
        var mine = audit()
        mine.saveUnanswered = true
        try await queue.enqueuePersonal(mine, photos: [Data([1])])
        queue.recordPersonalFailure(
            id: mine.id,
            error: NSError(domain: "FIRFirestoreErrorDomain", code: 7, userInfo: [NSLocalizedDescriptionKey: "TEST refused"]),
            countsAsAttempt: true
        )
        let kept = try XCTUnwrap(queue.pendingPersonal.first)
        XCTAssertNil(kept.saveUnanswered)
        let state = SiteAuditUploadState.resolve(
            isQueued: true, isUploading: false, isOnline: true,
            attemptCount: kept.attemptCount, maxAutoAttempts: .max, lastError: kept.lastError
        )
        XCTAssertEqual(state.errorText, "Last error: TEST refused")
    }

    /// An audit kept by an earlier build has no `saveUnanswered`.
    func testAnAuditKeptBeforeThisFieldIsStillRead() throws {
        var row = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(audit())) as? [String: Any])
        row["saveUnanswered"] = nil
        let read = try JSONDecoder().decode(PendingPersonalSiteAudit.self, from: JSONSerialization.data(withJSONObject: row))
        XCTAssertNil(read.saveUnanswered)
        XCTAssertEqual(read.items.count, 1)
    }
}
