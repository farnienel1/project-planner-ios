import XCTest
@testable import Project_Planner

/// RULEBOOK 1.86.0 §2 (owner decision 24 Nov): the "Not synced" page on iOS through `CanonicalBusinessEngine` —
/// `offlineSyncResultRows`, `offlineSyncResultNotificationText`, `offlineReplaceOrganizationReadDecision` — and the phone's
/// own store (`OfflineSyncResultStore`: rows per account, "Got it"). Expected text follows the web tests in
/// `lib/canonical/canonical.test.ts` ("1.86.0 offlineSyncResultRows").
@MainActor
final class Rulebook1860NotSyncedTests: XCTestCase {
    private let old = OfflineSyncSummaryBooking(dayKey: "2026-11-24", place: "J-1042 · Station Road", startTime: "07:00", endTime: "16:00")

    func testRowsSayWhatWasTriedAndWhatChanged() {
        var live = old
        live.startTime = "08:00"
        live.endTime = "17:00"
        let replace = OfflineSyncResultRecord(
            id: "r1", organizationId: "TEST-ORG", userId: "u1", kind: "replace", reason: "changed",
            attempted: OfflineSyncSummaryBooking(dayKey: "2026-11-24", place: "Office", timeSlot: "FULL_DAY"),
            replaced: [old], live: live, liveRead: true, atMs: 1_795_529_100_000
        )
        let gone = OfflineSyncResultRecord(
            id: "d1", organizationId: "TEST-ORG", userId: "u1", kind: "delete", reason: "changed",
            attempted: old, live: nil, liveRead: true, atMs: 1_795_529_000_000
        )
        let rows = CanonicalBusinessEngine.offlineSyncResultRows([replace.ruleInput, gone.ruleInput], timeZone: "Europe/London")
        XCTAssertEqual(rows.map(\.id), ["r1", "d1"])
        XCTAssertEqual(rows[0].title, "You tried to replace Tue 24 Nov · J-1042 · Station Road · 07:00–16:00 with Tue 24 Nov · Office · Full day")
        XCTAssertEqual(rows[0].detail, "Now 08:00–17:00")
        XCTAssertEqual(rows[0].dayKey, "2026-11-24")
        XCTAssertEqual(rows[1].detail, "Deleted on another device", "read as gone")
        XCTAssertEqual(rows[0].dismissLabel, "Got it")
        XCTAssertEqual(CanonicalBusinessEngine.offlineSyncResultTitle, "Not synced")
        XCTAssertEqual(
            CanonicalBusinessEngine.offlineSyncResultNotificationText(count: 2).body,
            "2 changes from this phone were not saved. Tap to see what happened."
        )
    }

    /// Owner 24 Nov (choice 12 tightened): wait only on a network failure.
    func testAnotherCompanysSettingsReadWaitsOnlyOnANetworkFailure() {
        XCTAssertEqual(CanonicalBusinessEngine.offlineReplaceOrganizationReadDecision(code: 14, exists: nil), "wait")
        XCTAssertEqual(CanonicalBusinessEngine.offlineReplaceOrganizationReadDecision(code: 4, exists: nil), "wait")
        XCTAssertEqual(CanonicalBusinessEngine.offlineReplaceOrganizationReadDecision(code: 7, exists: nil), "refusePermission")
        XCTAssertEqual(CanonicalBusinessEngine.offlineReplaceOrganizationReadDecision(code: 5, exists: nil), "refusePermission")
        XCTAssertEqual(CanonicalBusinessEngine.offlineReplaceOrganizationReadDecision(code: nil, exists: false), "refusePermission")
        XCTAssertEqual(FirebaseBackend.offlineReplaceOrganizationRefused.decision, "refusePermission")
    }

    func testTheStoreKeepsRowsPerAccountUntilGotIt() {
        let store = OfflineSyncResultStore(isolatedStorageKey: "TEST-offline-sync-results")
        store.record(OfflineSyncResultRecord(id: "e1", organizationId: "TEST-ORG", userId: "u1", kind: "edit", reason: "permission", attempted: old, atMs: 1))
        store.record(OfflineSyncResultRecord(id: "e2", organizationId: "TEST-ORG", userId: "u2", kind: "edit", reason: "missing", attempted: old, atMs: 2))
        XCTAssertEqual(store.rows(userId: "u1").map(\.id), ["e1"], "another account's rows never show")
        XCTAssertEqual(store.rows(userId: "u1").first?.detail, "You no longer have permission")
        store.dismiss(id: "e1")
        XCTAssertTrue(store.rows(userId: "u1").isEmpty)
        XCTAssertEqual(store.rows(userId: "u2").map(\.id), ["e2"])
    }

    // MARK: A new booking made without a signal that the server refuses (RULEBOOK 1.198.0, owner 26 Dec, point 7)

    /// Failure before: nothing was listed. Fails until the packed rulebook here is 1.198.0, which brings these words.
    func testARefusedNewBookingSaysTheRealReason() throws {
        func row(_ reason: String, organizationId: String = "TEST-ORG", timeZone: String? = nil, open: String = "TEST-ORG") -> RulebookOfflineSyncResultRow? {
            let record = OfflineSyncResultRecord(
                id: "c1", organizationId: organizationId, userId: "u1", kind: "create", reason: reason,
                attempted: old, atMs: 1_795_529_100_000, timeZone: timeZone
            )
            return CanonicalBusinessEngine.offlineSyncResultRows([record.ruleInput], timeZone: "Europe/London", openOrganizationId: open).first
        }
        XCTAssertEqual(row("permission")?.title, "You tried to book Tue 24 Nov · J-1042 · Station Road · 07:00–16:00")
        XCTAssertEqual(row("permission")?.detail, "You no longer have permission")
        XCTAssertEqual(row("leftCompany")?.detail, "You are no longer in that company")
        XCTAssertEqual(row("missing")?.detail, "Deleted on another device")
        XCTAssertEqual(row("permission", open: "test-org")?.dayKey, "2026-11-24", "its own company is open")
        XCTAssertNil(try XCTUnwrap(row("permission", open: "OTHER-ORG")).dayKey, "never the day of another company")
        XCTAssertNotEqual(row("permission", timeZone: "Africa/Johannesburg")?.whenText, row("permission")?.whenText)
        XCTAssertEqual(CanonicalBusinessEngine.offlineBookingRefusedReason(member: false, tombstoned: true), "leftCompany")
        XCTAssertEqual(CanonicalBusinessEngine.offlineBookingRefusedReason(member: true, tombstoned: true), "missing")
        XCTAssertEqual(CanonicalBusinessEngine.offlineBookingRefusedReason(member: nil, tombstoned: nil), "permission")
    }

    /// A change kept without a signal and refused for lack of right while the booking is still there: before, the one-time
    /// message said "cancelled or deleted on another device".
    func testARefusedChangeIsOnlyCalledDeletedWhenTheBookingIsGone() throws {
        func row(_ reason: String) -> RulebookOfflineSyncResultRow? {
            let record = OfflineSyncResultRecord(
                id: "e1", organizationId: "TEST-ORG", userId: "u1", kind: "edit", reason: reason, attempted: old, atMs: 1_795_529_100_000
            )
            return CanonicalBusinessEngine.offlineSyncResultRows([record.ruleInput], timeZone: "Europe/London").first
        }
        XCTAssertEqual(row("permission")?.title, "You tried to change Tue 24 Nov · J-1042 · Station Road · 07:00–16:00")
        XCTAssertEqual(row(CanonicalBusinessEngine.offlineBookingRefusedReason(member: true, tombstoned: false))?.detail, "You no longer have permission")
        XCTAssertEqual(row(CanonicalBusinessEngine.offlineBookingRefusedReason(member: true, tombstoned: true))?.detail, "Deleted on another device")
        XCTAssertEqual(row(CanonicalBusinessEngine.offlineBookingRefusedReason(member: false, tombstoned: nil))?.detail, "You are no longer in that company")

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let coordinator = try String(contentsOf: root.appendingPathComponent("Project Planner/Core/OfflineSyncCoordinator.swift"), encoding: .utf8)
        let process = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "static func processOutbox(", in: coordinator))
        // Only not-found is "gone" by itself; the message has the same words as the row.
        XCTAssertTrue(process.contains("let gone = BookingWritePatch.firestoreErrorCode(error) == 5"))
        XCTAssertTrue(process.contains("reason: gone ? \"missing\" : nil)"))
        XCTAssertTrue(process.contains("handleRefused(entry: entry, outbox: outbox, message: said)"))
        XCTAssertFalse(process.contains("handleRefused(entry: entry, outbox: outbox)"))
        let record = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "static func recordSaveRefused(", in: coordinator))
        XCTAssertTrue(record.contains("offlineBookingRefusedReason("))
        XCTAssertTrue(record.contains("kind: isCreate ? \"create\" : \"edit\""))
        let later = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "static func listIfRefusedLater(", in: coordinator))
        XCTAssertTrue(later.contains("guard bookingSaveIsCreate(entry) != nil else { return }"), "a change refused after a weak signal is listed too")
    }

    /// The booking whose change was refused (or discarded) is still on the server: before, it left this phone's schedule
    /// and nothing brought it back, because nothing had changed there.
    func testABookingWhoseChangeWasRefusedIsReadAgain() async throws {
        let store = BookingStore()
        let kept = Booking(operativeId: UUID(), projectId: UUID(), date: Date(), timeSlot: .fullDay, bookedBy: "TEST-u1")
        let refused = Booking(operativeId: UUID(), projectId: UUID(), date: Date(), timeSlot: .fullDay, bookedBy: "TEST-u1")
        store.bookings = [kept, refused]
        NotificationCenter.default.post(name: .offlineBookingReplayRefused, object: nil, userInfo: [
            "bookingId": refused.id.uuidString, "collection": "bookings", "operation": OfflineOutboxEntry.Operation.saveBooking.rawValue,
        ])
        for _ in 0..<50 where store.bookings.count > 1 { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(store.bookings.map(\.id), [kept.id], "this phone's copy goes first")

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Project Planner/Core")
        let labour = try String(contentsOf: root.appendingPathComponent("BookingStore.swift"), encoding: .utf8)
        let drop = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "func dropRefusedBooking(", in: labour))
        XCTAssertTrue(drop.contains("dropLocalCopyAfterLateRefusal(documentId: dropped.documentKey)"), "drops it and reads it again, under its stored spelling")
        let manager = try String(contentsOf: root.appendingPathComponent("ManagerScheduleStore.swift"), encoding: .utf8)
        XCTAssertTrue(manager.contains("self.dropLocalBooking(id: id)\n                // One that is still there comes back with the server's values, as after a late refusal below.\n                if shown { self.loadData(force: true) }"))
    }

    /// The day in the booking's own company, whatever the open company's clock says, and that company's job name.
    func testARefusedNewBookingIsShownAsItsOwnCompanyCallsIt() throws {
        let midnight = try XCTUnwrap(OrganizationWeekSupport.midnight(dayKey: "2026-12-28", timeZone: "Africa/Johannesburg"))
        let labour = Booking(operativeId: UUID(), projectId: UUID(), date: midnight, timeSlot: .fullDay, bookedBy: "TEST-u1")
        let shown = OfflineSyncSummary.ownCompany(labour: labour, manager: nil, timeZone: "Africa/Johannesburg", job: "J-7 · Harbour Road")
        XCTAssertEqual(shown?.dayKey, "2026-12-28")
        XCTAssertEqual(shown?.place, "J-7 · Harbour Road")
        let unread = OfflineSyncSummary.ownCompany(labour: labour, manager: nil, timeZone: nil, job: nil)
        XCTAssertNil(unread?.dayKey, "no day rather than a wrong one")
        XCTAssertNil(unread?.place, "never \"Deleted job\" for a job that could not be read")
        let office = ManagerSiteBooking(userId: "TEST-m1", date: midnight, timeSlot: .fullDay, locationType: .office)
        XCTAssertNil(OfflineSyncSummary.ownJobId(labour: nil, manager: office))
        XCTAssertEqual(
            OfflineSyncSummary.ownCompany(labour: nil, manager: office, timeZone: "Africa/Johannesburg", job: nil)?.place, "Office"
        )
    }

    /// Kept through a sign-out: a new booking is said to have been booked, an edit to have been changed.
    func testAKeptNewBookingIsACreate() throws {
        let labour = Booking(operativeId: UUID(), projectId: UUID(), date: Date(), timeSlot: .fullDay, bookedBy: "TEST-u1")
        let outbox = OfflineOutboxStore.shared
        outbox.clearAll()
        defer { outbox.clearAll() }
        outbox.enqueueSaveBooking(labour, organizationId: "TEST-ORG")
        let entry = try XCTUnwrap(outbox.entries.first)
        XCTAssertEqual(OfflineSyncCoordinator.notSyncedSummary(entry).kind, "create")
    }

    /// Handed to Firestore with a weak signal and refused after that: listed as well, once; never when it was saved.
    func testARefusalAfterTheWaitIsHeardOnce() {
        let pending = SDKPendingWrites.shared
        pending.removeAll()
        defer { pending.removeAll(); OfflineOutboxStore.shared.lastRefusalMessage = nil }
        let refused = NSError(domain: "FIRFirestoreErrorDomain", code: 7)
        var heard = 0
        let path = "organizations/TEST-ORG/bookings/TEST-b1"
        let first = pending.mark(path)
        pending.whenRefused(ticket: first) { heard += 1 }
        pending.settle(path, error: refused, ticket: first)
        XCTAssertEqual(heard, 1)
        let second = pending.mark(path)
        pending.whenRefused(ticket: second) { heard += 1 }
        pending.settle(path, error: nil, ticket: second)
        XCTAssertEqual(heard, 1, "saved: nothing to list")
        let third = pending.mark(path)
        pending.settle(path, error: refused, ticket: third)
        pending.whenRefused(ticket: third) { heard += 1 }
        XCTAssertEqual(heard, 2, "the refusal came first")
    }

    func testPlaceLabels() {
        XCTAssertEqual(OfflineSyncSummary.placeLabel(locationType: "office", locationId: nil, customName: nil), "Office")
        XCTAssertEqual(OfflineSyncSummary.placeLabel(locationType: "custom", locationId: nil, customName: " Yard "), "Yard")
        XCTAssertEqual(OfflineSyncSummary.jobLabel("unknown-job"), "Deleted job")
    }
}
