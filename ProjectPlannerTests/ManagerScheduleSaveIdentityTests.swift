import XCTest
@testable import Project_Planner

/// `ManagerScheduleStore.saveBookingReportingProblem` on its real path, with only the server's answer replaced
/// (`saveWriteTestSeam`). RULEBOOK 1.125.0 (P185, owner 16 Dec): the same times at another overtime rate are another
/// booking — before, the second was refused as "already on the schedule". And a create the server refuses leaves the phone,
/// as a labour booking does. Two stored bookings that look the same are both shown and neither is deleted (fault 90).
@MainActor
final class ManagerScheduleSaveIdentityTests: XCTestCase {
    /// The app's stores observe notifications and hop actors; they are kept alive as in the other store tests.
    private static var retained: [AnyObject] = []

    private let jobId = UUID()
    private var org = "TEST-ORG-MGR-SAVE"

    private struct Write {
        let booking: ManagerSiteBooking
        let changedFields: Set<String>?
        /// What the phone shows while the server is answering.
        let onPhone: Set<UUID>
    }

    nonisolated override func setUp() {
        super.setUp()
        JobAccessContext.updateViewer(nil)
    }

    nonisolated override func tearDown() {
        JobAccessContext.updateViewer(nil)
        super.tearDown()
    }

    private func booking(
        rate: Double? = nil, start: String = "08:00", end: String = "12:00", breakRemoved: Bool = false,
        type: ManagerLocationType = .project, place: UUID? = nil, custom: String? = nil, updatedAt: Date = Date()
    ) throws -> ManagerSiteBooking {
        ManagerSiteBooking(
            userId: "mgr-1",
            date: try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-07")),
            timeSlot: .customHours,
            locationType: type,
            locationId: type == .project || type == .smallWork ? (place ?? jobId) : nil,
            customLocationName: custom,
            workStartTime: start,
            workEndTime: end,
            isBreakRemoved: breakRemoved,
            otMultiplierOverride: rate,
            createdAt: updatedAt,
            updatedAt: updatedAt
        )
    }

    /// A store with `existing` on the phone whose server answers `refusal` (nil: accepted).
    private func makeStore(
        existing: [ManagerSiteBooking], refusal: NSError? = nil, writes: @escaping (Write) -> Void = { _ in }
    ) -> ManagerScheduleStore {
        let backend = FirebaseBackend()
        let store = ManagerScheduleStore()
        Self.retained += [backend, store]
        org = backend.resolvedOrganizationIdForOfflineWrites() ?? org
        store.setFirebaseBackend(backend)
        store.managerSiteBookings = existing
        store.saveWriteTestSeam = { [unowned store] booking, changedFields in
            writes(Write(booking: booking, changedFields: changedFields, onPhone: Set(store.managerSiteBookings.map(\.id))))
            if let refusal { throw refusal }
        }
        return store
    }

    private func refusal(_ code: Int) -> NSError {
        NSError(domain: "FIRFirestoreErrorDomain", code: code, userInfo: [NSLocalizedDescriptionKey: "TEST-refused"])
    }

    // MARK: The overtime rate is part of the booking

    func testTheSameTimesAtAnotherRateAreSavedAndNeitherIsHiddenOrDeleted() async throws {
        let old = Date(timeIntervalSince1970: 1_790_000_000)
        for (stored, wanted) in [(nil, 2), (2, nil), (1.5, 2)] as [(Double?, Double?)] {
            let first = try booking(rate: stored, updatedAt: old)
            let second = try booking(rate: wanted)
            var writes: [Write] = []
            let store = makeStore(existing: [first]) { writes.append($0) }
            let result = await store.saveBookingReportingProblem(second, organizationId: org)
            XCTAssertEqual(result, .saved, "\(String(describing: stored)) → \(String(describing: wanted))")
            XCTAssertEqual(writes.count, 1)
            XCTAssertNil(try XCTUnwrap(writes.first).changedFields, "a new booking, not an edit of the first")
            XCTAssertEqual(writes.first?.booking.otMultiplierOverride, wanted)
            XCTAssertEqual(writes.first?.onPhone, [first.id, second.id], "both on the schedule")
            XCTAssertEqual(Set(store.sortedOnce([first, second]).map(\.id)), [first.id, second.id], "neither is hidden")
        }
    }

    func testTheSameBookingAtTheSameRateIsStillOneBooking() async throws {
        let old = Date(timeIntervalSince1970: 1_790_000_000)
        for rate in [nil, 2] as [Double?] {
            let first = try booking(rate: rate, updatedAt: old)
            let second = try booking(rate: rate)
            var writes: [Write] = []
            let store = makeStore(existing: [first]) { writes.append($0) }
            let result = await store.saveBookingReportingProblem(second, organizationId: org)
            XCTAssertEqual(result, .refused("This booking is already on the schedule for that day and slot."))
            XCTAssertTrue(writes.isEmpty)
            XCTAssertEqual(store.managerSiteBookings.map(\.id), [first.id])
        }
    }

    /// Fault 90 (owner 24 Dec): two stored bookings that look the same (made on two devices) were shown as one, and the
    /// older was deleted for everybody 45 seconds after a load. Both are shown, in the same order each time.
    func testTwoStoredBookingsThatLookTheSameAreBothShown() throws {
        let old = Date(timeIntervalSince1970: 1_790_000_000)
        let first = try booking(updatedAt: old)
        let second = try booking()
        XCTAssertEqual(
            CanonicalBusinessEngine.bookingRequestIdentity(first.bookingRequest),
            CanonicalBusinessEngine.bookingRequestIdentity(second.bookingRequest), "a real double"
        )
        let store = makeStore(existing: [])
        let shown = store.sortedOnce([first, second]).map(\.id)
        XCTAssertEqual(Set(shown), [first.id, second.id])
        XCTAssertEqual(store.sortedOnce([second, first]).map(\.id), shown)
    }

    /// One stored booking read twice (the list, then the live listener) is still one row: its newest copy.
    func testOneStoredBookingIsShownOnce() throws {
        let old = Date(timeIntervalSince1970: 1_790_000_000)
        let stored = try booking(updatedAt: old)
        var newer = stored
        newer.workEndTime = "13:00"
        newer.updatedAt = old.addingTimeInterval(60)
        let store = makeStore(existing: [])
        for read in [[stored, newer], [newer, stored]] {
            XCTAssertEqual(store.sortedOnce(read).map(\.workEndTime), ["13:00"])
        }
        let later = try booking(start: "13:00", end: "16:00", updatedAt: old)
        XCTAssertEqual(store.sortedOnce([later, stored]).map(\.id), [stored.id, later.id], "by day and time, as before")
    }

    /// With both on the phone, one of them is still edited; making a booking the same as another is still refused.
    func testOneOfTwoThatLookTheSameCanStillBeEdited() async throws {
        let first = try booking()
        let second = try booking()
        var edited = first
        edited.locationId = nil
        edited.locationType = .custom
        edited.customLocationName = "TEST-Yard"
        var writes: [Write] = []
        let store = makeStore(existing: [first, second]) { writes.append($0) }
        let unchanged = await store.saveBookingReportingProblem(first, organizationId: org)
        XCTAssertEqual(unchanged, .saved, "it was not refused as already on the schedule")
        let moved = await store.saveBookingReportingProblem(edited, organizationId: org)
        XCTAssertEqual(moved, .saved)
        XCTAssertEqual(writes.map(\.booking.id), [first.id])
        // A save reads the list again, and nobody is signed in here: a fresh store holds the two as they now are.
        let after = makeStore(existing: [edited, second])
        let back = await after.saveBookingReportingProblem(first, organizationId: org)
        XCTAssertEqual(back, .refused("This booking is already on the schedule for that day and slot."))
    }

    /// The last manager booking was deleted on another phone or the website: the server answers "none". Before, everybody
    /// who reads every booking (admins and managers) kept it on the schedule until the app was restarted.
    func testTheServersNoneEmptiesTheScheduleForAnAdminToo() throws {
        JobAccessContext.updateViewer(JobAccessViewer(
            role: CanonicalBusinessEngine.CanonicalStaffAccountRole(isSuperAdmin: false, isAdmin: true, isManager: false, isOperativeMode: false),
            projectsToggle: true,
            smallWorksToggle: true,
            uid: "TEST-admin",
            ids: ["TEST-admin"],
            email: "TEST-admin@x.t"
        ))
        let store = makeStore(existing: [try booking(), try booking(start: "13:00", end: "16:00")])
        defer { OfflineManagerScheduleLocalStore.save([], organizationId: org) }
        store.applyRemoteManagerBookings([], organizationId: org)
        XCTAssertTrue(store.managerSiteBookings.isEmpty)
        XCTAssertTrue(OfflineManagerScheduleLocalStore.load(organizationId: org).isEmpty, "nor in the copy kept for no signal")
    }

    /// The app deletes a manager booking only when a person asks for it.
    func testNoBookingIsDeletedByItself() throws {
        let path = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Core/ManagerScheduleStore.swift")
        let store = try String(contentsOf: path, encoding: .utf8)
        let start = try XCTUnwrap(store.range(of: "func loadData(force: Bool = false) {"))
        let end = try XCTUnwrap(store.range(of: "private func writeRefusal(", range: start.upperBound..<store.endIndex))
        XCTAssertFalse(store[start.lowerBound..<end.lowerBound].contains("deleteManagerSiteBooking("))
    }

    func testALabourBookingCarriesItsRateToo() {
        var plain = LogicFixtures.booking(on: Date())
        plain.otMultiplierOverride = nil
        var priced = plain
        priced.otMultiplierOverride = 2
        XCTAssertFalse(CanonicalBusinessEngine.isSameBookingRequest(
            plain.bookingRequest(personId: "op-1"), priced.bookingRequest(personId: "op-1")
        ))
        XCTAssertTrue(CanonicalBusinessEngine.isSameBookingRequest(
            priced.bookingRequest(personId: "op-1"), priced.bookingRequest(personId: "op-1")
        ))
    }

    // MARK: A refused save

    /// 3 invalid-argument, 7 permission-denied, 16 unauthenticated: a create the server refuses is not on the server.
    func testARefusedCreateLeavesThePhone() async throws {
        for code in [3, 7, 16] {
            let kept = try booking()
            let new = try booking(start: "13:00", end: "16:00")
            var writes: [Write] = []
            let store = makeStore(existing: [kept], refusal: refusal(code)) { writes.append($0) }
            OfflineManagerScheduleLocalStore.save([kept], organizationId: org)
            defer { OfflineManagerScheduleLocalStore.save([], organizationId: org) }
            let result = await store.saveBookingReportingProblem(new, organizationId: org)
            guard case .refused(let message) = result else { return XCTFail("code \(code): \(result)") }
            XCTAssertEqual(message, code == 7 ? CanonicalBusinessEngine.bookingReplayRefusedMessage : "TEST-refused")
            XCTAssertEqual(store.errorMessage, message)
            XCTAssertEqual(writes.first?.onPhone, [kept.id, new.id], "shown while it is being saved")
            XCTAssertEqual(store.managerSiteBookings.map(\.id), [kept.id], "code \(code)")
            XCTAssertEqual(OfflineManagerScheduleLocalStore.load(organizationId: org).map(\.id), [kept.id], "nor in the offline copy")
        }
    }

    /// A refused edit is a booking the server still has: it stays, and the listener brings the server's values.
    func testARefusedEditKeepsTheBooking() async throws {
        let stored = try booking()
        var edited = stored
        edited.workEndTime = "13:00"
        var writes: [Write] = []
        let store = makeStore(existing: [stored], refusal: refusal(3)) { writes.append($0) }
        defer { OfflineManagerScheduleLocalStore.save([], organizationId: org) }
        let result = await store.saveBookingReportingProblem(edited, organizationId: org)
        XCTAssertEqual(result, .refused("TEST-refused"))
        XCTAssertEqual(writes.first?.changedFields, ["workEndTime"])
        XCTAssertEqual(store.managerSiteBookings.map(\.id), [stored.id])
    }

    /// Deleted on another phone or the website while Edit booking was open: refused in the words an operative's booking
    /// gets, never written (nor kept to be sent later) as a new booking.
    func testAnEditOfADeletedBookingIsNeverMadeAgain() async throws {
        let kept = try booking()
        let gone = try booking(start: "13:00", end: "16:00")
        var edited = gone
        edited.workEndTime = "17:00"
        var writes: [Write] = []
        let store = makeStore(existing: [kept]) { writes.append($0) }
        let waiting = OfflineOutboxStore.shared.entries.count
        let result = await store.saveBookingReportingProblem(edited, openedAs: gone, organizationId: org)
        XCTAssertEqual(result, .refused(BookingStore.editedBookingGoneMessage))
        XCTAssertEqual(store.errorMessage, BookingStore.editedBookingGoneMessage)
        XCTAssertTrue(writes.isEmpty)
        XCTAssertEqual(store.managerSiteBookings.map(\.id), [kept.id])
        XCTAssertEqual(OfflineOutboxStore.shared.entries.count, waiting)

        let labour = BookingStore()
        labour.bookings = []
        let operatives = await labour.updateBookingReportingProblem(LogicFixtures.booking(on: Date()))
        XCTAssertEqual(operatives, result, "the same words for an operative's booking")
    }

    /// An edit that waited for a signal is sent as an edit, whatever happened to the booking meanwhile: one that is gone
    /// from the server is refused there (`editOfMissingDocumentIsRefused`), never created.
    func testAWaitingEditIsSentAsAnEdit() throws {
        let outbox = OfflineOutboxStore.shared
        outbox.clearAll()
        defer { outbox.clearAll() }
        let stored = try booking()
        var edited = stored
        edited.workEndTime = "13:00"
        outbox.enqueueSaveManagerSiteBooking(edited, changedFields: ["workEndTime"], organizationId: org, previous: stored)
        let entry = try XCTUnwrap(outbox.entries.first)
        let payload = try JSONDecoder().decode(OfflineSaveManagerSiteBookingPayload.self, from: entry.payload)
        XCTAssertEqual(payload.changedFields, ["workEndTime"])
        XCTAssertEqual(CanonicalBusinessEngine.editOfMissingDocumentIsRefused(isCreate: false, exists: false), true)
        XCTAssertTrue(CanonicalBusinessEngine.bookingReplayRefusedIsFinal(errorCode: 5, isCreate: false))
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let replay = try String(
            contentsOf: root.appendingPathComponent("Project Planner/Core/OfflineSyncCoordinator.swift"), encoding: .utf8
        )
        XCTAssertTrue(replay.contains("try await firebaseBackend.saveManagerSiteBooking(\n                    payload.booking,\n                    organizationId: entry.organizationId,\n                    changedFields: payload.changedFields.map { Set($0) }"))
    }

    /// The write has no other way round the seam, and the screens ask with the rate they are about to store.
    func testTheScreensPassTheRate() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner")
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
        let labourFlow = try source("Views/BookLabourFlowView.swift")
        XCTAssertTrue(labourFlow.contains("otMultiplierOverride: requestedRate\n            ) { continue }"))
        XCTAssertTrue(labourFlow.contains("otMultiplierOverride: storedRate\n                    ) {\n                        continue"))
        let mySchedule = try source("Views/MyScheduleView.swift")
        XCTAssertTrue(mySchedule.contains(
            "otMultiplierOverride: storedOvertimeRate(overtimeRate, timeSlot: timeSlot, on: day),\n                    ignoringBookingId"
        ))
        let reader = try source("FirebaseBackend.swift")
        XCTAssertTrue(reader.contains("booking.otMultiplierOverride = (data[\"otMultiplierOverride\"] as? NSNumber)?.doubleValue"))
    }
}
