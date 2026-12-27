import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.190.0 §29 (P836): a change to a saved audit sends only what was changed, over what is stored now.
@MainActor
final class SiteAuditEditSaveTests: XCTestCase {
    private let first = UUID(uuidString: "AAAAAAAA-0000-4000-8000-000000000001")!
    private let second = UUID(uuidString: "BBBBBBBB-0000-4000-8000-000000000002")!
    private let added = UUID(uuidString: "CCCCCCCC-0000-4000-8000-000000000003")!
    private let taken = Date(timeIntervalSince1970: 1_790_000_000)

    private func item(_ id: UUID, _ title: String, _ url: String?) -> SiteAuditItem {
        SiteAuditItem(
            id: id, title: title, location: "", assignee: "", comments: "", annotations: "",
            imageURL: url, imageCapturedAt: taken, createdAt: taken
        )
    }

    private func audit(title: String = "Level 1", day: Date? = nil, visible: Bool = true, items: [SiteAuditItem]) -> SiteAudit {
        SiteAudit(
            id: UUID(uuidString: "DDDDDDDD-0000-4000-8000-000000000004")!, projectId: UUID(), projectJobNumber: "J-1", projectName: "Site",
            type: .general, customTitle: title, authorName: "Ann", date: day ?? taken, items: items,
            createdAt: taken, createdByUserId: "U1", visibleToOperatives: visible
        )
    }

    private func stored(_ items: [SiteAuditItem]) -> [String: Any] {
        ["type": "General", "customTitle": "Level 1", "visibleToOperatives": true, "items": items.map { FirebaseBackend.siteAuditItemRow($0) }]
    }

    private func answer(opened: SiteAudit, next: SiteAudit, stored: [String: Any]) throws -> SiteAuditEditSave.Answer {
        try XCTUnwrap(SiteAuditEditSave.answer(SiteAuditEditSave.input(opened: opened, next: next, user: nil), stored: stored, date: next.date))
    }

    private func titles(_ answer: SiteAuditEditSave.Answer) -> [String] {
        (answer.fields["items"] as? [[String: Any]] ?? []).compactMap { $0["title"] as? String }
    }

    func testAColleaguesChangeStays() throws {
        let opened = audit(items: [item(first, "One", "u1"), item(second, "Two", "u2")])
        let next = audit(title: "Level 2", items: [item(first, "One changed", "u1"), item(second, "Two", "u2"), item(added, "Three", "u3")])
        let result = try answer(opened: opened, next: next, stored: stored([item(first, "One", "u1"), item(second, "Two by a colleague", "u2b")]))
        XCTAssertEqual(titles(result), ["One changed", "Two by a colleague", "Three"])
        XCTAssertEqual(result.fields["customTitle"] as? String, "Level 2")
        XCTAssertEqual(Set(result.fields.keys), ["customTitle", "items"], "the day, the kind and who sees it were not changed")
        let rows = try XCTUnwrap(result.fields["items"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["imageURL"] as? String }, ["u1", "u2b", "u3"])
        XCTAssertEqual(rows[0]["imageCapturedAt"] as? Timestamp, Timestamp(date: taken))
        XCTAssertNil(result.error)
    }

    func testNothingChangedWritesNothing() throws {
        let opened = audit(items: [item(first, "One", "u1")])
        XCTAssertTrue(try answer(opened: opened, next: opened, stored: stored([item(first, "Other words", "u1")])).fields.isEmpty)
    }

    func testAnItemTakenOffMeanwhileIsSaid() throws {
        let opened = audit(items: [item(first, "One", "u1"), item(second, "Two", "u2")])
        let next = audit(items: [item(first, "One changed", "u1"), item(second, "Two", "u2")])
        let result = try answer(opened: opened, next: next, stored: stored([item(second, "Two", "u2")]))
        XCTAssertEqual(result.droppedItemIds.count, 1)
        XCTAssertNotNil(SiteAuditEditSave.droppedItemsText(result.droppedItemIds))
        XCTAssertNil(SiteAuditEditSave.droppedItemsText([]))
    }

    func testAnAuditIsNeverLeftWithoutItems() throws {
        let opened = audit(items: [item(first, "One", "u1"), item(second, "Two", "u2")])
        let next = audit(items: [item(first, "One", "u1")])
        XCTAssertNotNil(try answer(opened: opened, next: next, stored: stored([item(second, "Two", "u2")])).error)
    }

    func testTheDayAndWhoSeesItAreWrittenWhenChanged() throws {
        let opened = audit(items: [item(first, "One", "u1")])
        let next = audit(day: taken.addingTimeInterval(3 * 86_400), visible: false, items: opened.items)
        let result = try answer(opened: opened, next: next, stored: stored(opened.items))
        XCTAssertEqual(result.fields["date"] as? Timestamp, Timestamp(date: next.date))
        XCTAssertEqual(result.fields["visibleToOperatives"] as? Bool, false)
        XCTAssertEqual(result.fields.count, 2)
    }

    // MARK: A change that can never be saved

    func testWhichRefusalsAreFinal() {
        let deleted = RecordDeletedElsewhereError(collection: "siteAudits", documentId: "TEST-A")
        XCTAssertEqual(SiteAuditEditSave.finalRefusal(deleted), RecordDeletedElsewhereError.message)
        XCTAssertEqual(SiteAuditEditSave.finalRefusal(deleted as NSError), RecordDeletedElsewhereError.message, "as a transaction gives it back")
        XCTAssertEqual(SiteAuditEditSave.finalRefusal(RecordEditRefusedError(message: "Keep one photo.") as NSError), "Keep one photo.")
        XCTAssertNil(SiteAuditEditSave.finalRefusal(NSError(domain: "TEST-network", code: 14)))

        let state = SiteAuditUploadState.resolve(
            isQueued: false, isUploading: false, isOnline: true, attemptCount: 0, maxAutoAttempts: 5, refusedReason: "Keep one photo."
        )
        XCTAssertEqual(state, .refused(reason: "Keep one photo."))
        XCTAssertEqual(state.statusText, "Change not saved")
        XCTAssertEqual(state.errorText, "Keep one photo.")
        XCTAssertNil(state.detailText)
        XCTAssertFalse(state.showsRetryButton)
    }

    /// The page after Submit: a change that is not saved has that one title, and its reason once.
    func testThePageAfterSubmitHasOneTitleForARefusal() {
        func page(_ state: SiteAuditUploadState, isUpdate: Bool) -> [String?] {
            let text = state.pageText(isUpdate: isUpdate)
            return [text.barTitle, text.headline, text.line]
        }
        XCTAssertEqual(page(.refused(reason: "Keep one photo."), isUpdate: true), ["", "Change not saved", nil])
        // As before.
        XCTAssertEqual(page(.saved, isUpdate: true), ["Audit updated", "Audit updated", "Changes saved · PDF ready"])
        XCTAssertEqual(page(.saved, isUpdate: false), ["Audit submitted", "Audit submitted", "Saved · PDF ready"])
        XCTAssertEqual(page(.uploading, isUpdate: true), ["Audit updated", "PDF ready", SiteAuditUploadState.uploading.statusText])
        XCTAssertEqual(page(.uploading, isUpdate: false), ["Audit submitted", "PDF ready", SiteAuditUploadState.uploading.statusText])
    }

    /// While that page is open it says the reason, and the message does not say it again.
    func testTheReasonIsOnThePageOrInTheMessage() async throws {
        let queue = SiteAuditOfflineStore.shared, outbox = OfflineOutboxStore.shared
        let change = audit(items: [item(first, "One", "u1")])
        let id = change.id
        defer {
            queue.follow(nil)
            queue.remove(id: id)
            outbox.lastRefusalMessage = nil
        }
        outbox.lastRefusalMessage = nil
        func refuse() async throws {
            try await queue.enqueue(audit: change, organizationId: "TEST-org", draftItems: [], opened: change)
            let record = try XCTUnwrap(queue.pending.first { $0.id == id })
            XCTAssertTrue(queue.removeRefusedChange(record, error: RecordDeletedElsewhereError(collection: "siteAudits", documentId: "TEST-A")))
            XCTAssertEqual(queue.refusedText[id], RecordDeletedElsewhereError.message)
        }
        queue.follow(id)
        try await refuse()
        XCTAssertNil(outbox.lastRefusalMessage)

        queue.follow(nil)
        try await refuse()
        XCTAssertNotNil(outbox.lastRefusalMessage, "the page is closed")
        queue.follow(UUID())
        XCTAssertNotNil(outbox.lastRefusalMessage, "another audit's page")
        queue.follow(id)
        XCTAssertNil(outbox.lastRefusalMessage, "refused just before its page was there")
        outbox.lastRefusalMessage = "Another change."
        queue.follow(id)
        XCTAssertEqual(outbox.lastRefusalMessage, "Another change.")
    }

    func testAFinalRefusalIsSaidOnceAndLeavesTheQueue() async throws {
        let queue = SiteAuditOfflineStore.shared
        let id = UUID(uuidString: "DDDDDDDD-0000-4000-8000-000000000004")!
        defer {
            queue.remove(id: id)
            OfflineOutboxStore.shared.lastRefusalMessage = nil
        }
        OfflineOutboxStore.shared.lastRefusalMessage = nil
        let change = audit(items: [item(first, "One", "u1")])
        let deleted = RecordDeletedElsewhereError(collection: "siteAudits", documentId: "TEST-A")

        // A new audit was never saved before: it stays, as before.
        try await queue.enqueue(audit: change, organizationId: "TEST-org", draftItems: [])
        var record = try XCTUnwrap(queue.pending.first { $0.id == id })
        XCTAssertFalse(queue.removeRefusedChange(record, error: deleted))

        try await queue.enqueue(audit: change, organizationId: "TEST-org", draftItems: [], opened: change)
        XCTAssertFalse(queue.removeRefusedChange(record, error: deleted), "a newer copy waits")
        record = try XCTUnwrap(queue.pending.first { $0.id == id })
        XCTAssertFalse(queue.removeRefusedChange(record, error: NSError(domain: "TEST-network", code: 14)), "tried again")
        XCTAssertTrue(queue.isQueued(id: id))
        XCTAssertNil(OfflineOutboxStore.shared.lastRefusalMessage)

        XCTAssertTrue(queue.removeRefusedChange(record, error: deleted))
        XCTAssertFalse(queue.isQueued(id: id))
        XCTAssertEqual(OfflineOutboxStore.shared.lastRefusalMessage, "Level 1: \(RecordDeletedElsewhereError.message)")
        XCTAssertEqual(queue.refusedText[id], RecordDeletedElsewhereError.message)
        OfflineOutboxStore.shared.lastRefusalMessage = nil
        XCTAssertFalse(queue.removeRefusedChange(record, error: deleted))
        XCTAssertNil(OfflineOutboxStore.shared.lastRefusalMessage, "said once")
    }

    func testARecordQueuedByAnEarlierVersionStillOpens() throws {
        let record = PendingSiteAuditRecord(
            id: UUID(), organizationId: "org", audit: audit(items: []), localImageNames: [:], createdAt: taken, opened: audit(items: [])
        )
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        XCTAssertNotNil(json.removeValue(forKey: "opened"))
        let old = try JSONDecoder().decode(PendingSiteAuditRecord.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(old.opened)
    }
}
