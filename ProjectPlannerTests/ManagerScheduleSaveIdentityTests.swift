import XCTest
@testable import Project_Planner

/// `ManagerScheduleStore.saveBookingReportingProblem` on its real path, with only the server's answer replaced
/// (`saveWriteTestSeam`). RULEBOOK 1.125.0 (P185, owner 16 Dec): the same times at another overtime rate are another
/// booking — before, the second was refused as "already on the schedule" and `duplicatesToDelete` named the older one
/// for deletion. And a create the server refuses leaves the phone, as a labour booking does.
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
            XCTAssertTrue(store.duplicatesToDelete(from: [first, second]).isEmpty, "the older one is never deleted")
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
            XCTAssertEqual(store.duplicatesToDelete(from: [first, second]).map(\.id), [first.id], "unchanged: the older copy")
        }
    }

    /// Every other part of `bookingRequestIdentity`, as the website's `managerBookingIdentityInput`: a difference in any
    /// one of them is never a duplicate to delete.
    func testEveryPartOfTheIdentityKeepsTwoBookingsApart() throws {
        let base = try booking()
        var otherPerson = try booking()
        otherPerson.userId = "mgr-2"
        var otherDay = try booking()
        otherDay.date = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-08"))
        let others: [(String, ManagerSiteBooking)] = [
            ("start", try booking(start: "09:00")),
            ("finish", try booking(end: "13:00")),
            ("break off", try booking(breakRemoved: true)),
            ("rate", try booking(rate: 2)),
            ("job", try booking(place: UUID())),
            ("kind of place", try booking(type: .smallWork)),
            ("office", try booking(type: .office)),
            ("person", otherPerson),
            ("day", otherDay),
        ]
        let store = makeStore(existing: [])
        for (name, other) in others {
            XCTAssertTrue(store.duplicatesToDelete(from: [base, other]).isEmpty, name)
        }
        let yard = try booking(type: .custom, custom: "TEST-Yard")
        XCTAssertTrue(store.duplicatesToDelete(from: [yard, try booking(type: .custom, custom: "TEST-Depot")]).isEmpty)
        XCTAssertEqual(store.duplicatesToDelete(from: [yard, try booking(type: .custom, custom: "test-yard")]).count, 1)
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
