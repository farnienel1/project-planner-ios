import XCTest
import FirebaseFirestore
@testable import Project_Planner

/// RULEBOOK 1.138.1 §13 `booking_cancelled` on iOS: `bookingCancelledNotices` through `CanonicalBusinessEngine`, the type,
/// the "Booking cancelled" switch, `bookedByUserId` on creates only, and which deletes are told. Expected values were
/// checked in node against the packed `canonical-business.js` 1.138.1.
@MainActor
final class Rulebook1381Tests: XCTestCase {
    override func setUp() async throws {
        OfflineOutboxStore.shared.clearAll()
    }

    override func tearDown() async throws {
        BookingCancelledNotice.sentForTesting = nil
        OfflineOutboxStore.shared.clearAll()
    }

    // MARK: The rule

    private var cancelled: CancelledBookingInput {
        CancelledBookingInput(
            id: "B1", collection: "bookings", personId: "op1", dayKey: "2026-12-22", status: "Confirmed",
            bookedBy: "x", bookedByUserId: "m2", jobId: "J1"
        )
    }

    private func notices(alreadyNotified: [String] = [], today: String = "2026-12-22") -> [RulebookBookingCancelledNotice]? {
        CanonicalBusinessEngine.bookingCancelledNotices(
            booking: cancelled,
            job: ["id": "J1", "jobNumber": "C1", "siteName": "Site", "collection": "projects", "managerIds": ["m1"]],
            actor: ["id": "a", "email": "a@x", "firstName": "Ann", "surname": "Lee"],
            roster: [
                ["id": "a", "email": "a@x", "firstName": "Ann", "surname": "Lee", "isActive": true, "role": "admin"],
                ["id": "m1", "email": "m1@x", "isActive": true, "role": "manager"],
                ["id": "m2", "email": "m2@x", "isActive": true, "role": "manager"],
            ],
            operatives: [["id": "op1", "firstName": "Sam", "lastName": "S", "email": "s@x"]],
            managers: [],
            todayDayKey: today,
            alreadyNotifiedUserIds: alreadyNotified
        )
    }

    func testTheBookerAndTheJobsManagersAreTold() throws {
        let rows = try XCTUnwrap(notices())
        XCTAssertEqual(rows.map(\.recipientUserId), ["m2", "m1"])
        XCTAssertEqual(rows.map(\.id), ["5DA4B93E-4DFD-4221-84F8-81B745789733", "7FD60D36-B94C-4177-B883-31946DC15464"])
        for row in rows {
            XCTAssertEqual(row.title, "Booking cancelled")
            XCTAssertTrue(row.message.contains("Ann Lee has cancelled Sam S's booking for C1 Site on 22 Dec 2026."), row.message)
            XCTAssertEqual(row.dayKey, "2026-12-22")
            XCTAssertEqual(row.relatedId, "J1")
            XCTAssertEqual(row.catalogue, "projects")
            XCTAssertNotNil(UUID(uuidString: row.id))
        }
    }

    func testAPastDayAndSomeoneAlreadyToldGetNothing() throws {
        XCTAssertEqual(try XCTUnwrap(notices(today: "2026-12-23")), [])
        XCTAssertEqual(try XCTUnwrap(notices(alreadyNotified: ["m1"])).map(\.recipientUserId), ["m2"])
    }

    /// 1.138.1: every users document is passed, so the account that booked is told, not a leftover on the same email.
    func testTheAccountThatBookedWinsOverALeftoverOnTheSameEmail() throws {
        let rows = try XCTUnwrap(CanonicalBusinessEngine.bookingCancelledNotices(
            booking: cancelled,
            job: ["id": "J1", "jobNumber": "C1", "siteName": "Site", "collection": "projects", "managerIds": ["old-m2"]],
            actor: ["id": "a", "email": "a@x"],
            roster: [
                ["id": "a", "email": "a@x", "isActive": true, "role": "admin"],
                ["id": "old-m2", "email": "m2@x", "isActive": true, "role": "admin"],
                ["id": "m2", "email": "m2@x", "isActive": true, "role": "manager"],
            ],
            operatives: [],
            managers: [],
            todayDayKey: "2026-12-22",
            alreadyNotifiedUserIds: []
        ))
        XCTAssertEqual(rows.map(\.recipientUserId), ["m2"])
    }

    // MARK: The booking handed to the rule

    func testAPlaceThatIsNotAJobHasNoJob() {
        let office = CancelledBookingInput(
            id: "M1", collection: "managerSiteBookings", personId: "m1", dayKey: "2026-12-22", locationType: "office", jobId: "J1"
        )
        XCTAssertNil(office.jobId)
        let site = CancelledBookingInput(
            id: "M1", collection: "managerSiteBookings", personId: "m1", dayKey: "2026-12-22", locationType: "small_work", jobId: "J1"
        )
        XCTAssertEqual(site.jobId, "J1")
        XCTAssertTrue(site.json["status"] is NSNull)
    }

    func testAStoredDocumentIsReadThroughTheRulebookReaders() throws {
        let labour = try XCTUnwrap(CancelledBookingInput(collection: "bookings", documentId: "b-1", document: [
            "operativeId": "op1", "projectId": "J1", "date": "2026-12-22T12:00:00Z", "timeSlot": "AM", "status": "Confirmed",
            "bookedBy": "Pat Lee", "bookedByUserId": "uid-pat",
        ]))
        XCTAssertEqual(labour.id, "b-1")
        XCTAssertEqual(labour.personId, "op1")
        XCTAssertEqual(labour.jobId, "J1")
        XCTAssertEqual(labour.bookedBy, "Pat Lee")
        XCTAssertEqual(labour.bookedByUserId, "uid-pat")
        let manager = try XCTUnwrap(CancelledBookingInput(collection: "managerSiteBookings", documentId: "m-1", document: [
            "userId": "m1", "date": "2026-12-22T12:00:00Z", "timeSlot": "AM", "locationType": "office", "bookedByUserId": "uid-pat",
        ]))
        XCTAssertEqual(manager.locationType, "office")
        XCTAssertEqual(manager.bookedByUserId, "uid-pat")
        XCTAssertNil(manager.jobId)
        XCTAssertNil(CancelledBookingInput(collection: "subcontractorBookings", documentId: "s-1", document: [:]))
    }

    // MARK: Type, switch and destination

    func testTheTypeDecodesAndOpensAsBookingCreated() throws {
        XCTAssertEqual(AppNotification.NotificationType(rawValue: "booking_cancelled"), .bookingCancelled)
        let opened = ["booking_cancelled", "booking_created"].map { type in
            CanonicalBusinessEngine.notificationDestination(
                type: type, relatedId: "J1", dayKey: "2026-12-22", catalogue: "projects", role: "manager", deepLinkUserId: nil
            )
        }
        XCTAssertEqual(try XCTUnwrap(opened[0]).kind, "projectScheduling")
        XCTAssertEqual(opened[0], opened[1])
    }

    func testTheSwitchIsOnByDefaultAndStopsThePushOnly() throws {
        var prefs = try XCTUnwrap(CanonicalBusinessEngine.parseUserNotificationPreferences(nil))
        XCTAssertEqual(prefs["bookingCancelled"], true)
        XCTAssertEqual(CanonicalBusinessEngine.notificationPreferenceAllowsDelivery(prefs: prefs, type: "booking_cancelled"), true)
        prefs["bookingCancelled"] = false
        XCTAssertEqual(CanonicalBusinessEngine.notificationPreferenceAllowsDelivery(prefs: prefs, type: "booking_cancelled"), false)
        XCTAssertEqual(
            CanonicalBusinessEngine.userNotificationPreferenceFieldPatch(["bookingCancelled": false]),
            ["notificationPreferences.bookingCancelled": false]
        )
        XCTAssertEqual(CanonicalBusinessEngine.notificationPreferenceCopy("bookingCancelled")?.label, "Booking cancelled")
    }

    func testAdminsAndManagersSeeTheSwitchAndOperativesDoNot() {
        func visible(admin: Bool = false, manager: Bool = false, operative: Bool = false) -> Bool? {
            CanonicalBusinessEngine.notificationPreferenceIsVisible(
                "bookingCancelled",
                audience: CanonicalBusinessEngine.CanonicalNotificationPreferenceAudience(
                    role: CanonicalBusinessEngine.CanonicalStaffAccountRole(
                        isSuperAdmin: false, isAdmin: admin, isManager: manager, isOperativeMode: operative
                    ),
                    catalogue: CanonicalBusinessEngine.CanonicalWorkCatalogueToggles(projects: true, smallWorks: true),
                    canManagePeople: false,
                    canManageClients: false,
                    canManageMaterials: true
                )
            )
        }
        XCTAssertEqual(visible(admin: true), true)
        XCTAssertEqual(visible(manager: true), true)
        XCTAssertEqual(visible(operative: true), false)
    }

    // MARK: `bookedByUserId`

    func testTheBookerIsWrittenOnACreateOnly() throws {
        var booking = LogicFixtures.booking(on: Date())
        let before = BookingWritePatch.deleteFingerprint(booking)
        booking.bookedByUserId = "uid-pat"
        XCTAssertEqual(BookingWritePatch.labourValues(booking, deletesClearedFields: false)["bookedByUserId"] as? String, "uid-pat")
        XCTAssertNil(BookingWritePatch.labourValues(booking, deletesClearedFields: true)["bookedByUserId"])
        XCTAssertFalse(BookingWritePatch.labourFieldNames.contains("bookedByUserId"))
        XCTAssertFalse(BookingWritePatch.managerFieldNames.contains("bookedByUserId"))
        XCTAssertEqual(BookingWritePatch.deleteFingerprint(booking), before)
        // The offline queue keeps it, and an item queued by an older build still decodes.
        let queued = try JSONDecoder().decode(Booking.self, from: JSONEncoder().encode(booking))
        XCTAssertEqual(queued.bookedByUserId, "uid-pat")
    }

    // MARK: Which deletes are told

    private func queuedDelete(_ operation: OfflineOutboxEntry.Operation = .deleteBooking) throws -> OfflineDeleteBookingPayload {
        let entry = try XCTUnwrap(OfflineOutboxStore.shared.entries.first { $0.operation == operation })
        return try JSONDecoder().decode(OfflineDeleteBookingPayload.self, from: entry.payload)
    }

    private var told: [String] = []

    private func recordTold() {
        told = []
        BookingCancelledNotice.sentForTesting = { [weak self] in self?.told.append($0.id) }
    }

    private func managerBooking(bookedBy: String? = nil) -> ManagerSiteBooking {
        var booking = ManagerSiteBooking(userId: "user-1", date: Date(), timeSlot: .fullDay, locationType: .office)
        booking.bookedByUserId = bookedBy
        return booking
    }

    /// `offlineDeleteReplayDecision` for the queued delete, then what the replay tells.
    private func replay(
        _ payload: OfflineDeleteBookingPayload, live: [String: Any]?, tombstoned: Bool = false, mayDelete: Bool = true
    ) -> String {
        let decision = CanonicalBusinessEngine.offlineDeleteReplayDecision(
            bookingId: payload.documentId ?? "", collection: "bookings", fingerprint: payload.fingerprint ?? "",
            createdOffline: false, live: live, tombstoned: tombstoned, mayDelete: mayDelete, timeZone: "Europe/London"
        )
        BookingCancelledNotice.deleteReplayed(decision: decision, payload: payload, organizationId: "TEST-ORG")
        return decision
    }

    func testAReplayTellsOnlyAnAppliedDelete() throws {
        recordTold()
        let booking = LogicFixtures.booking(on: Date())
        OfflineOutboxStore.shared.enqueueDeleteBooking(booking, fingerprint: "not-the-live-one", organizationId: "TEST-ORG")
        let queued = try queuedDelete()
        XCTAssertNil(queued.sendsCancelledNotice)
        let live: [String: Any] = ["operativeId": "op1", "projectId": "J1", "timeSlot": "AM", "status": "Confirmed"]
        XCTAssertEqual(replay(queued, live: live), "refuseChanged")
        XCTAssertEqual(replay(queued, live: live, mayDelete: false), "refusePermission")
        XCTAssertEqual(replay(queued, live: nil), "alreadyGone")
        XCTAssertEqual(told, [])
        BookingCancelledNotice.deleteReplayed(decision: "apply", payload: queued, organizationId: "TEST-ORG")
        XCTAssertEqual(told, [booking.documentKey])
    }

    func testAMyScheduleEditIsSilentOnlineAndOffline() throws {
        recordTold()
        let booking = managerBooking()
        let hold = BookingCancelledNoticeHold()
        BookingCancelledNotice.managerSite(booking, organizationId: "TEST-ORG", hold: hold)
        hold.releaseUnlessReplaced(bookingId: booking.id, saves: [.refused("no"), .queued("Pending sync")])
        XCTAssertEqual(told, [])

        OfflineOutboxStore.shared.enqueueDeleteManagerSiteBooking(
            booking, fingerprint: "f", organizationId: "TEST-ORG", sendsCancelledNotice: false
        )
        XCTAssertEqual(try queuedDelete(.deleteManagerSiteBooking).sendsCancelledNotice, false)
        BookingCancelledNotice.deleteReplayed(
            decision: "apply", payload: try queuedDelete(.deleteManagerSiteBooking), organizationId: "TEST-ORG"
        )
        XCTAssertEqual(told, [])
    }

    /// The old booking was deleted and every new save refused: it is really gone, so it is told once.
    func testAnEditWhoseSaveIsRefusedIsACancellation() throws {
        recordTold()
        let booking = managerBooking()
        let hold = BookingCancelledNoticeHold()
        BookingCancelledNotice.managerSite(booking, organizationId: "TEST-ORG", hold: hold)
        hold.releaseUnlessReplaced(bookingId: booking.id, saves: [.refused("no")])
        hold.releaseUnlessReplaced(bookingId: booking.id, saves: [.refused("no")])
        XCTAssertEqual(told, [booking.documentKey])

        // The delete itself is still queued: the replay tells it.
        let offline = managerBooking()
        OfflineOutboxStore.shared.enqueueDeleteManagerSiteBooking(
            offline, fingerprint: "f", organizationId: "TEST-ORG", sendsCancelledNotice: false
        )
        BookingCancelledNoticeHold().releaseUnlessReplaced(bookingId: offline.id, saves: [.refused("no")])
        XCTAssertNil(try queuedDelete(.deleteManagerSiteBooking).sendsCancelledNotice)

        // Firestore still held the delete: told when it lands.
        let late = managerBooking()
        let lateHold = BookingCancelledNoticeHold()
        lateHold.releaseUnlessReplaced(bookingId: late.id, saves: [])
        XCTAssertEqual(told, [booking.documentKey])
        BookingCancelledNotice.managerSite(late, organizationId: "TEST-ORG", hold: lateHold)
        XCTAssertEqual(told, [booking.documentKey, late.documentKey])
    }

    /// Undo or a refused replay brings the booking back: deleting it again is a cancellation.
    func testALaterDeleteOfARestoredBookingIsTold() throws {
        recordTold()
        let booking = LogicFixtures.booking(on: Date())
        let outbox = OfflineOutboxStore.shared
        outbox.enqueueDeleteBooking(booking, fingerprint: "f", organizationId: "TEST-ORG", sendsCancelledNotice: false)
        XCTAssertEqual(try queuedDelete().sendsCancelledNotice, false)
        outbox.clearAll()
        outbox.enqueueDeleteBooking(booking, fingerprint: "f", organizationId: "TEST-ORG")
        XCTAssertNil(try queuedDelete().sendsCancelledNotice)
        BookingCancelledNotice.labour(booking, organizationId: "TEST-ORG")
        XCTAssertEqual(told, [booking.documentKey])
    }

    func testAnEditKeepsWhoBookedIt() {
        let old = managerBooking(bookedBy: "uid-pat")
        XCTAssertEqual(ManagerScheduleStore.bookerToStore(previous: nil, replacing: old, signedInUserId: "me"), "uid-pat")
        XCTAssertNil(ManagerScheduleStore.bookerToStore(previous: nil, replacing: managerBooking(), signedInUserId: "me"))
        XCTAssertEqual(ManagerScheduleStore.bookerToStore(previous: old, replacing: nil, signedInUserId: "me"), "uid-pat")
        XCTAssertEqual(ManagerScheduleStore.bookerToStore(previous: nil, replacing: nil, signedInUserId: "me"), "me")
    }

    func testTheNoticeIsDroppedWhenThePersonOrCompanyChanged() {
        let then = CancelledNoticeSession(userId: "u1", organizationId: "ORG-1")
        XCTAssertTrue(then.isStill(then))
        XCTAssertFalse(then.isStill(CancelledNoticeSession(userId: "u2", organizationId: "ORG-1")))
        XCTAssertFalse(then.isStill(CancelledNoticeSession(userId: "u1", organizationId: "ORG-2")))
        XCTAssertFalse(then.isStill(CancelledNoticeSession(userId: "u1", organizationId: nil)))
        // A replay at launch, before the company has opened.
        XCTAssertTrue(CancelledNoticeSession(userId: "u1", organizationId: nil).isStill(then))
        XCTAssertFalse(CancelledNoticeSession(userId: "", organizationId: nil).isStill(CancelledNoticeSession(userId: "", organizationId: nil)))
    }
}
