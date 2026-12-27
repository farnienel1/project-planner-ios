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

    // MARK: The sign-outs themselves

    /// The phone's own queue with one change of TEST-a and one another account left in it; both are taken away again.
    private func sharedQueueOfTwo() -> OfflineOutboxStore {
        let shared = OfflineOutboxStore.shared
        shared.clearAll()
        queueLeave(shared, id: "TEST-shared-a", userId: "TEST-a", organizationId: "test-org")
        queueLeave(shared, id: "TEST-shared-b", userId: "TEST-b", organizationId: "test-org")
        addTeardownBlock {
            await MainActor.run {
                OfflineOutboxStore.shared.signedOutByPerson(userId: "TEST-a")
                OfflineOutboxStore.shared.signedOutByPerson(userId: "TEST-b")
            }
        }
        return shared
    }

    private func keptTestIds(_ store: OfflineOutboxStore) -> Set<String> {
        Set(store.kept.map(\.entityId).filter { $0.hasPrefix("TEST-shared-") })
    }

    private func backend() -> FirebaseBackend {
        let backend = FirebaseBackend()
        Self.retained.append(backend)
        return backend
    }

    func testTheAppsSignOutKeepsAndCountsTheirOwnAndLeavesAnotherAccounts() throws {
        let shared = sharedQueueOfTwo()
        let backend = backend()
        backend.clearDeviceQueuesOnSignOut(draftsOfUserId: "TEST-a", keepDrafts: true)
        XCTAssertEqual(backend.keptChangesAtLastSignOut, 1, "only their own is counted on the sign-in page")
        XCTAssertTrue(shared.entries.isEmpty)
        XCTAssertEqual(keptTestIds(shared), ["TEST-shared-a", "TEST-shared-b"])
        XCTAssertNotNil(try XCTUnwrap(shared.kept.first { $0.entityId == "TEST-shared-a" }).keptSinceMs, "the 30 days run")
    }

    func testAChosenSignOutRemovesTheirOwnAndLeavesAnotherAccounts() {
        let shared = sharedQueueOfTwo()
        let backend = backend()
        backend.clearDeviceQueuesOnSignOut(draftsOfUserId: "TEST-a", keepDrafts: false)
        XCTAssertEqual(backend.keptChangesAtLastSignOut, 0)
        XCTAssertTrue(shared.entries.isEmpty)
        XCTAssertEqual(keptTestIds(shared), ["TEST-shared-b"])
    }

    /// The next person on a shared phone may have an account that names no company.
    func testTheOwnCompanyOfOnePersonIsNotTheNextOnes() {
        for keep in [true, false] {
            let backend = backend()
            backend.sharedUserOrganizationId = "TEST-home"
            backend.clearDeviceQueuesOnSignOut(draftsOfUserId: "TEST-nobody", keepDrafts: keep)
            XCTAssertNil(backend.sharedUserOrganizationId)
            XCTAssertNil(backend.deviceSessionProfile)
        }
    }

    /// The same when Firebase ends the session itself.
    func testNorWhenFirebaseEndsTheSession() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Project Planner/FirebaseBackend.swift"), encoding: .utf8)
        let ended = try XCTUnwrap(text.range(of: "print(\"Firebase user signed out.\")"))
        let part = String(text[ended.upperBound...].prefix(1500))
        XCTAssertTrue(part.contains("self.sharedUserOrganizationId = nil"))
        XCTAssertTrue(part.contains("self.deviceSessionProfile = nil"))
    }

    /// Firebase ends the session while the account is being deleted, so their changes were put aside and the sign-out that
    /// follows knows nobody.
    func testADeletedAccountLeavesNothingWaiting() async throws {
        let shared = sharedQueueOfTwo()
        let backend = backend()
        shared.signedOutByApp(userId: "TEST-a")
        await DeleteMyAccountView.clearThisPhone(of: "TEST-a")
        backend.clearDeviceQueuesOnSignOut(draftsOfUserId: nil, keepDrafts: false)
        XCTAssertTrue(shared.entries.isEmpty)
        XCTAssertEqual(keptTestIds(shared), ["TEST-shared-b"], "another account's stay for them")
        XCTAssertEqual(backend.keptChangesAtLastSignOut, 0)

        // The session was still there: their changes were still in the queue.
        queueLeave(shared, id: "TEST-shared-a", userId: "TEST-a", organizationId: "test-org")
        await DeleteMyAccountView.clearThisPhone(of: "TEST-a")
        XCTAssertTrue(shared.entries.isEmpty)
        XCTAssertEqual(keptTestIds(shared), ["TEST-shared-b"])
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views/DeleteMyAccountView.swift")
        XCTAssertTrue(try String(contentsOf: root, encoding: .utf8).contains("await Self.clearThisPhone(of: uid)"))
    }

    /// Firebase may have dropped the account before the app signs out: the last one signed in on this phone is used.
    func testTheLastSignedInAccountIsKnownWithoutFirebase() throws {
        let key = "cached_organizationOwnerUserId"
        let before = UserDefaults.standard.string(forKey: key)
        defer { UserDefaults.standard.set(before, forKey: key) }
        let backend = backend()
        UserDefaults.standard.set(" TEST-a ", forKey: key)
        XCTAssertEqual(backend.lastSignedInUserId, "TEST-a")
        UserDefaults.standard.removeObject(forKey: key)
        XCTAssertNil(backend.lastSignedInUserId)
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner")
        let source = try String(contentsOf: root.appendingPathComponent("FirebaseBackend.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("auth.currentUser?.uid ?? (keepDrafts ? lastSignedInUserId : nil)"))
        let question = try String(contentsOf: root.appendingPathComponent("Views/SignOutConfirmation.swift"), encoding: .utf8)
        XCTAssertTrue(question.contains("if PendingSyncCount.sendable > 0 {"), "Sync now only with something it can send")
    }

    /// A queue saved by the version before this one has none of the new fields.
    func testAnOlderQueueIsStillRead() throws {
        let store = store()
        store.enqueueOwnNotificationToggles(
            userId: "TEST-a", fields: ["notificationPreferences.materials": .bool(false)], organizationId: "test-org"
        )
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(store.entries)) as? [[String: Any]])
        let row = try XCTUnwrap(saved.first)
        XCTAssertNil(row["keptSinceMs"])
        XCTAssertNil(row["keptThroughSignOut"])
        let payload = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(row["payload"] as? String)))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        XCTAssertNil(fields["before"])

        let read = try JSONDecoder().decode([OfflineOutboxEntry].self, from: JSONSerialization.data(withJSONObject: saved))
        XCTAssertEqual(read.map(\.entityId), ["notifications_TEST-a"])
        XCTAssertNil(read.first?.keptSinceMs)
        XCTAssertNil(read.first?.keptThroughSignOut)
        let old = try JSONDecoder().decode(OfflinePartialUpdatePayload.self, from: payload)
        XCTAssertNil(old.before)
        // What the phone had is not known, so it is never written over the server's.
        XCTAssertEqual(
            OfflineSyncCoordinator.keptPartialUpdateDecision(
                old, operation: .saveOwnNotificationToggles, live: ["notificationPreferences": ["materials": true]]
            ),
            "refuseChanged"
        )
    }

    // MARK: Tax numbers and switches

    func testKeptTaxNumbersAreSentOverWhatThePhoneHadOnly() throws {
        let store = store()
        func queue(_ utr: String, before: String) {
            store.enqueueOwnProfileFields(
                userId: "TEST-a",
                fields: [
                    "utrNumber": .string(utr), "vatNumber": .string(""), "updatedByUserId": .string("TEST-a"),
                    "updatedAt": .serverTimestamp,
                ],
                organizationId: "test-org", documentPath: "users/TEST-a/private/taxIds", replacesDocument: true,
                stampsWriteMetadata: false, entityId: UserStore.billingOutboxEntityId(userId: "TEST-a"),
                before: ["utrNumber": .string(before), "vatNumber": .string("")]
            )
        }
        queue("222", before: "111")
        queue("333", before: "222")
        XCTAssertEqual(store.entries.count, 1)
        let payload = try JSONDecoder().decode(
            OfflinePartialUpdatePayload.self, from: try XCTUnwrap(store.entries.first).payload
        )
        XCTAssertEqual(payload.before?["utrNumber"], .string("111"), "the first change keeps what was stored")
        func decision(_ live: [String: Any]?) -> String? {
            OfflineSyncCoordinator.keptPartialUpdateDecision(payload, operation: .saveOwnProfileFields, live: live)
        }
        XCTAssertEqual(decision(["utrNumber": "111", "vatNumber": "", "updatedByUserId": "TEST-admin"]), "send")
        XCTAssertEqual(decision(["utrNumber": "444", "vatNumber": "", "updatedByUserId": "TEST-a"]), "refuseChanged")
        XCTAssertEqual(decision(["utrNumber": "333", "vatNumber": "", "updatedByUserId": "TEST-admin"]), "alreadySaved")
        XCTAssertEqual(decision(nil), "send", "none stored yet")
    }

    func testASwitchNeverStoredStaysMissingInWhatThePhoneHad() {
        let path = "notificationPreferences.materials"
        XCTAssertEqual(AppSettingsStore.switchesBefore([path: false], stored: [:]), [path: .null])
        XCTAssertEqual(AppSettingsStore.switchesBefore([path: false], stored: ["materials": true]), [path: .bool(true)])
        XCTAssertEqual(AppSettingsStore.switchesBefore([path: false], stored: nil), [path: .bool(true)])
        let toggle = OfflinePartialUpdatePayload(
            documentPath: "users/TEST-a", fields: [path: .bool(false)], isCreate: false, userId: "TEST-a",
            before: AppSettingsStore.switchesBefore([path: false], stored: [:])
        )
        func decision(_ live: [String: Any]) -> String? {
            OfflineSyncCoordinator.keptPartialUpdateDecision(toggle, operation: .saveOwnNotificationToggles, live: live)
        }
        XCTAssertEqual(decision(["firstName": "TEST"]), "send", "still never stored")
        XCTAssertEqual(decision(["notificationPreferences": ["materials": true]]), "refuseChanged", "set on another device since")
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
