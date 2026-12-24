import XCTest
@testable import Project_Planner

/// RULEBOOK §2 offline rules and booking tombstones, through the packed rulebook
/// (`bookingTombstonePath`, `bookingTombstoneWriteFields`, `bookingReplayRefusedIsFinal`).
@MainActor
final class OfflineBookingTombstoneTests: XCTestCase {
    func testTombstonePathAndFieldsComeFromTheRulebook() {
        XCTAssertEqual(
            CanonicalBusinessEngine.bookingTombstonePath(organizationId: "TEST-org", bookingId: "ABC-1"),
            "organizations/TEST-org/deletedBookings/ABC-1"
        )
        XCTAssertNil(CanonicalBusinessEngine.bookingTombstonePath(organizationId: "TEST-org", bookingId: "a/b"))

        let fields = CanonicalBusinessEngine.bookingTombstoneWriteFields(
            bookingId: "ABC-1", collection: "bookings", deletedBy: "uid-1", deletedFrom: "ios"
        )
        XCTAssertEqual(fields?["bookingId"] as? String, "ABC-1")
        XCTAssertEqual(fields?["collection"] as? String, "bookings")
        XCTAssertEqual(fields?["deletedBy"] as? String, "uid-1")
        XCTAssertEqual(fields?["deletedFrom"] as? String, "ios")
        // Only the tombstone's own keys: no write metadata (the rule refuses anything else).
        XCTAssertEqual(Set(fields?.keys.map { $0 } ?? []), ["bookingId", "collection", "deletedBy", "deletedFrom"])
        XCTAssertNil(CanonicalBusinessEngine.bookingTombstoneWriteFields(
            bookingId: "ABC-1", collection: "holidayBookings", deletedBy: "uid-1"
        ))
    }

    func testPermissionDeniedReplayIsFinal() {
        XCTAssertTrue(CanonicalBusinessEngine.bookingReplayRefusedIsFinal(errorCode: 7))
        XCTAssertFalse(CanonicalBusinessEngine.bookingReplayRefusedIsFinal(errorCode: 14))
        XCTAssertEqual(
            CanonicalBusinessEngine.bookingReplayRefusedMessage,
            "This booking was cancelled or deleted on another device."
        )
        let denied = NSError(domain: "FIRFirestoreErrorDomain", code: 7)
        XCTAssertTrue(BookingWritePatch.isRefusedFinal(denied))
        // Code 7 from another domain is not a Firestore refusal.
        XCTAssertFalse(BookingWritePatch.isRefusedFinal(NSError(domain: NSURLErrorDomain, code: 7)))
    }

    /// Rulebook 1.2.0: not-found is final on an edit replay (`isCreate` false), not on a create or unknown.
    func testNotFoundEditReplayIsFinal() {
        let notFound = NSError(domain: "FIRFirestoreErrorDomain", code: 5)
        XCTAssertTrue(BookingWritePatch.isRefusedFinal(notFound, isCreate: false))
        XCTAssertFalse(BookingWritePatch.isRefusedFinal(notFound, isCreate: true))
        XCTAssertFalse(BookingWritePatch.isRefusedFinal(notFound, isCreate: nil))
        XCTAssertTrue(BookingWritePatch.isRefusedFinal(NSError(domain: "FIRFirestoreErrorDomain", code: 7), isCreate: true))
    }

    func testEditWritesOnlyChangedFields() {
        let old = Booking(
            operativeId: UUID(),
            projectId: UUID(),
            date: Date(timeIntervalSince1970: 1_800_000_000),
            timeSlot: .fullDay,
            bookedBy: "TEST-manager"
        )
        var edited = old
        edited.status = .cancelled
        edited.notes = "TEST-note"
        XCTAssertEqual(BookingWritePatch.changedLabourFields(from: old, to: edited), ["status", "notes"])
        let patch = BookingWritePatch.patch(
            BookingWritePatch.labourValues(edited, deletesClearedFields: true),
            fields: ["status", "notes"]
        )
        XCTAssertEqual(Set(patch.keys), ["status", "notes"])
        XCTAssertEqual(patch["status"] as? String, BookingStatus.cancelled.rawValue)
    }

    func testOfflinePolicyTableCoversEveryAction() {
        XCTAssertEqual(OfflinePolicy.availability(.createBooking), .allowedOffline)
        // Rulebook 1.33.0 (owner decision 4 Nov): deleting a labour or manager schedule booking is queued offline with
        // its tombstone; a subcontractor booking stays online only; there is no cancel action.
        XCTAssertEqual(OfflinePolicy.availability(.deleteBooking), .allowedOffline)
        XCTAssertTrue(OfflinePolicy.queuesWhileOffline(.deleteBooking, isOnline: false))
        XCTAssertEqual(OfflinePolicy.availability(.deleteSubcontractorBooking), .onlineOnly)
        XCTAssertEqual(OfflinePolicy.deleteAction(collection: "bookings"), .deleteBooking)
        XCTAssertEqual(OfflinePolicy.deleteAction(collection: "managerSiteBookings"), .deleteBooking)
        XCTAssertEqual(OfflinePolicy.deleteAction(collection: "subcontractorBookings"), .deleteSubcontractorBooking)
        XCTAssertNil(OfflineAction(rawValue: "booking.cancel"))
        XCTAssertEqual(OfflinePolicy.availability(.annualLeaveRequest), .allowedOffline)
        XCTAssertEqual(OfflinePolicy.availability(.ownNotificationToggles), .allowedOffline)
        XCTAssertEqual(OfflinePolicy.availability(.currency), .onlineOnly)
        XCTAssertEqual(OfflinePolicy.availability(.userInvites), .onlineOnly)
        XCTAssertEqual(OfflinePolicy.availability(.clashApproval), .onlineOnly)
        XCTAssertEqual(OfflinePolicy.availability(.switchOrganization), .onlineOnly)
        XCTAssertEqual(OfflinePolicy.availability(.weeklyReport), .readOnlyOffline)
        XCTAssertFalse(OfflinePolicy.isEnabled(.paymentRuns, isOnline: false))
        XCTAssertTrue(OfflinePolicy.isEnabled(.paymentRuns, isOnline: true))
        XCTAssertEqual(
            OfflinePolicy.offlineMessage(.warningSettings, isOnline: false, lastSyncedAt: nil),
            "Connect to the internet to change this"
        )
        XCTAssertNil(OfflinePolicy.offlineMessage(.editBooking, isOnline: false, lastSyncedAt: nil))
        XCTAssertTrue(
            OfflinePolicy.lastUpdatedMessage(Date(timeIntervalSince1970: 0))?.hasPrefix("Last updated ") == true
        )
        XCTAssertEqual(OfflinePolicy.pendingSyncMessage, "Pending sync")
        // Every Swift id is a row of the script's `OFFLINE_ACTIONS`.
        let table = CanonicalBusinessEngine.constant("OFFLINE_ACTIONS", as: [String: String].self) ?? [:]
        for action in OfflineAction.allCases {
            XCTAssertNotNil(table[action.rawValue], action.rawValue)
        }
        // Every action has a row (the switch is exhaustive); the raw ids are unique for the Android port.
        XCTAssertEqual(Set(OfflineAction.allCases.map(\.rawValue)).count, OfflineAction.allCases.count)
        // Both ways (web `canonical.test.ts` compares the same lists): every row has an id here, except the toolbox
        // talk signature, which keeps its own offline path (`UnlistedOfflineAction`).
        let named = Set(OfflineAction.allCases.map(\.rawValue))
        let rows = CanonicalBusinessEngine.constant("OFFLINE_ACTIONS", as: [String: String].self) ?? [:]
        XCTAssertEqual(Set(rows.keys).subtracting(named), [UnlistedOfflineAction.signToolboxTalk.rawValue])
        XCTAssertEqual(OfflinePolicy.availability(OfflineAction.saveDeadlines), .onlineOnly)
    }
}
