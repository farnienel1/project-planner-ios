import XCTest
import FirebaseFirestore
@testable import Project_Planner

/// RULEBOOK 1.190.0 §2, the owner's list of 26 Dec: 46 (a sign-out the app makes keeps what waits on the phone) and
/// 45 (a manager's own waiting day stays on My Schedule).
@MainActor
final class KeptChangesTests: XCTestCase {
    private let day: Double = 24 * 60 * 60 * 1000
    private static var retained: [AnyObject] = []

    private func store() -> OfflineOutboxStore {
        let key = "offline_outbox_test_\(UUID().uuidString)"
        let store = OfflineOutboxStore(isolatedStorageKey: key)
        Self.retained.append(store)
        addTeardownBlock {
            UserDefaults.standard.removeObject(forKey: key)
            UserDefaults.standard.removeObject(forKey: key + "_kept")
        }
        return store
    }

    private func queueLeave(_ store: OfflineOutboxStore, id: String, userId: String, organizationId: String) {
        store.enqueueAnnualLeaveRequest(
            documentPath: "organizations/\(organizationId)/holidayBookings/\(id)",
            fields: ["startDate": .date(Date(timeIntervalSince1970: 1_800_000_000)), "status": .string("pending")],
            isCreate: true,
            userId: userId,
            organizationId: organizationId
        )
    }

    func testAForcedSignOutKeepsThePersonsOwnChangesAndNobodyElseSeesThem() {
        let store = store()
        queueLeave(store, id: "TEST-leave-1", userId: "TEST-a", organizationId: "test-org")
        XCTAssertEqual(store.signedOutByApp(userId: "TEST-a", nowMs: 1_000), 1)
        XCTAssertTrue(store.entries.isEmpty, "not counted, shown or sent for the next person")
        XCTAssertEqual(store.kept.first?.keptSinceMs, 1_000)

        XCTAssertTrue(store.takeBackKept(userId: "TEST-b", organizationId: "test-org", nowMs: 2_000).isEmpty)
        XCTAssertTrue(store.entries.isEmpty, "another account never gets them")
        store.signedOutByPerson(userId: "TEST-b", nowMs: 3_000)
        XCTAssertEqual(store.kept.count, 1, "another account's sign-out never removes them")

        XCTAssertTrue(store.takeBackKept(userId: "TEST-a", organizationId: "other-org", nowMs: 4_000).isEmpty)
        XCTAssertEqual(store.kept.count, 1, "it waits for its own company")
        XCTAssertTrue(store.takeBackKept(userId: "TEST-a", organizationId: "test-org", nowMs: 5_000).isEmpty)
        XCTAssertEqual(store.entries.map(\.entityId), ["TEST-leave-1"])
        XCTAssertEqual(store.entries.first?.keptThroughSignOut, true, "asked about before it is sent")
        XCTAssertNil(store.entries.first?.keptSinceMs)
        XCTAssertTrue(store.kept.isEmpty)
    }

    func testAfterThirtyDaysItIsNotSentButSaid() {
        let store = store()
        queueLeave(store, id: "TEST-leave-2", userId: "TEST-a", organizationId: "test-org")
        store.signedOutByApp(userId: "TEST-a", nowMs: 1_000)
        let notSent = store.takeBackKept(userId: "TEST-a", organizationId: "test-org", nowMs: 1_000 + 31 * day)
        XCTAssertEqual(notSent.map(\.reason), ["waitedTooLong"])
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertTrue(store.kept.isEmpty)
        let shown = OfflineSyncCoordinator.notSyncedSummary(notSent[0].entry)
        XCTAssertEqual(shown.kind, "edit")
        XCTAssertEqual(shown.attempted?.place, "Annual leave request")
    }

    func testASignOutThePersonChoseRemovesTheirOwn() {
        let store = store()
        queueLeave(store, id: "TEST-leave-3", userId: "TEST-a", organizationId: "test-org")
        store.signedOutByPerson(userId: "TEST-a", nowMs: 1_000)
        XCTAssertTrue(store.entries.isEmpty)
        XCTAssertTrue(store.kept.isEmpty)
    }

    func testTheWordsUnderTheReason() {
        XCTAssertNil(CanonicalBusinessEngine.waitingChangesKeptText(count: 0))
        XCTAssertEqual(
            CanonicalBusinessEngine.waitingChangesKeptText(count: 1),
            "1 change you made without a signal is still on this phone. Sign in here again within 30 days to send it."
        )
    }

    // MARK: Never over something newer

    private func editPayload(previous: Booking?, note: String) -> OfflineSaveBookingPayload {
        var edited = previous ?? LogicFixtures.booking(on: Date(timeIntervalSince1970: 1_800_000_000))
        edited.notes = note
        return OfflineSaveBookingPayload(
            booking: edited, changedFields: ["notes"], baselineFingerprint: nil, previousBooking: previous
        )
    }

    private func live(_ booking: Booking) -> [String: Any] {
        BookingWritePatch.labourValues(booking, deletesClearedFields: false)
    }

    func testAKeptEditIsSentOnlyOverWhatThePhoneLastHad() {
        var stored = LogicFixtures.booking(on: Date(timeIntervalSince1970: 1_800_000_000))
        stored.operativeKey = "TEST-operative"
        let payload = editPayload(previous: stored, note: "New note")
        XCTAssertEqual(OfflineSyncCoordinator.keptLabourDecision(payload, live: live(stored), tombstoned: false), "send")
        XCTAssertEqual(OfflineSyncCoordinator.keptLabourDecision(payload, live: live(payload.booking), tombstoned: false), "alreadySaved")
        var changed = stored
        changed.notes = "A colleague's note"
        XCTAssertEqual(OfflineSyncCoordinator.keptLabourDecision(payload, live: live(changed), tombstoned: false), "refuseChanged")
        XCTAssertEqual(OfflineSyncCoordinator.keptLabourDecision(payload, live: nil, tombstoned: false), "gone")
        let unknown = OfflineSaveBookingPayload(booking: payload.booking, changedFields: ["notes"])
        XCTAssertEqual(OfflineSyncCoordinator.keptLabourDecision(unknown, live: live(stored), tombstoned: false), "refuseChanged")
    }

    func testAKeptNewBookingIsSentOnce() {
        let booking = LogicFixtures.booking(on: Date(timeIntervalSince1970: 1_800_000_000))
        let payload = OfflineSaveBookingPayload(booking: booking)
        XCTAssertEqual(OfflineSyncCoordinator.keptLabourDecision(payload, live: nil, tombstoned: false), "send")
        XCTAssertEqual(OfflineSyncCoordinator.keptLabourDecision(payload, live: live(booking), tombstoned: false), "alreadySaved")
        XCTAssertEqual(OfflineSyncCoordinator.keptLabourDecision(payload, live: nil, tombstoned: true), "gone")
    }

    func testAKeptLeaveRequestAndASwitch() {
        let request = OfflinePartialUpdatePayload(
            documentPath: "organizations/test-org/holidayBookings/1",
            fields: ["status": .string("pending"), "createdAt": .serverTimestamp], isCreate: true, userId: "TEST-a"
        )
        XCTAssertEqual(
            OfflineSyncCoordinator.keptPartialUpdateDecision(request, operation: .saveAnnualLeaveRequest, live: nil), "send"
        )
        let toggle = OfflinePartialUpdatePayload(
            documentPath: "users/TEST-a", fields: ["notificationPreferences.materials": .bool(false)], isCreate: false,
            userId: "TEST-a", before: ["notificationPreferences.materials": .bool(true)]
        )
        let on: [String: Any] = ["notificationPreferences": ["materials": true]]
        let off: [String: Any] = ["notificationPreferences": ["materials": false]]
        XCTAssertEqual(
            OfflineSyncCoordinator.keptPartialUpdateDecision(toggle, operation: .saveOwnNotificationToggles, live: on), "send"
        )
        XCTAssertEqual(
            OfflineSyncCoordinator.keptPartialUpdateDecision(toggle, operation: .saveOwnNotificationToggles, live: off), "alreadySaved"
        )
    }

    // MARK: 45

    func testAManagersWaitingDayStaysOverTheServersList() throws {
        let store = store()
        let onServer = LogicFixtures.managerBooking(on: Date(timeIntervalSince1970: 1_800_000_000), start: "08:00", end: "12:00")
        let waiting = LogicFixtures.managerBooking(on: Date(timeIntervalSince1970: 1_800_086_400), start: "13:00", end: "17:00")
        store.enqueueSaveManagerSiteBooking(waiting, organizationId: "test-org")
        let shown = try XCTUnwrap(ManagerScheduleStore.overlayingQueue(
            [onServer], queue: store.queuedManagerChanges(organizationId: "test-org"), organizationId: "test-org", userId: nil
        ))
        XCTAssertEqual(Set(shown.map(\.id)), [onServer.id, waiting.id])

        // Sent: the server has it, and it is there once.
        let after = try XCTUnwrap(ManagerScheduleStore.overlayingQueue(
            [onServer, waiting], queue: store.queuedManagerChanges(organizationId: "test-org"), organizationId: "test-org", userId: nil
        ))
        XCTAssertEqual(after.count, 2)

        // A waiting edit shows as it will be; another company's queue never counts.
        var edited = onServer
        edited.workEndTime = "13:30"
        store.enqueueSaveManagerSiteBooking(edited, changedFields: ["workEndTime"], organizationId: "test-org")
        let withEdit = try XCTUnwrap(ManagerScheduleStore.overlayingQueue(
            [onServer], queue: store.queuedManagerChanges(organizationId: "test-org"), organizationId: "test-org", userId: nil
        ))
        XCTAssertEqual(withEdit.first { $0.id == onServer.id }?.workEndTime, "13:30")
        XCTAssertTrue(store.queuedManagerChanges(organizationId: "other-org").items.isEmpty)
    }
}
