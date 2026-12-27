import XCTest
@testable import Project_Planner

/// RULEBOOK 1.137.0 §2 `annual_leave.remove_for_other` (owner decision 21 Dec, P411): removing someone else's leave
/// needs a connection and is never kept for later; removing your own leave is still queued offline.
@MainActor
final class OtherLeaveRemoveOnlineOnlyTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner").appendingPathComponent(path), encoding: .utf8)
    }

    private func occurrences(of needle: String, in text: String) -> Int {
        text.components(separatedBy: needle).count - 1
    }

    private func approvedLeave() throws -> HolidayBooking {
        let day = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-02"))
        return HolidayBooking(organizationId: "TEST-ORG", userId: "TEST-u", startDate: day, endDate: day, status: .approved)
    }

    func testTheRulebookTable() {
        XCTAssertEqual(OfflinePolicy.availability(.annualLeaveRemoveForOther), .onlineOnly)
        XCTAssertEqual(OfflinePolicy.availability(.annualLeaveRemoveOwn), .allowedOffline)
        XCTAssertFalse(OfflinePolicy.isEnabled(.annualLeaveRemoveForOther, isOnline: false))
        XCTAssertTrue(OfflinePolicy.isEnabled(.annualLeaveRemoveForOther, isOnline: true))
        XCTAssertTrue(OfflinePolicy.isEnabled(.annualLeaveRemoveOwn, isOnline: false))
        XCTAssertEqual(OfflinePolicy.onlineOnlyMessage, "Connect to the internet to change this")
    }

    func testTheConfirmWordsAreTheRulebooks() {
        let copy = CanonicalBusinessEngine.constant("OTHER_LEAVE_REMOVE_COPY", as: RulebookOtherLeaveRemoveCopy.self)
        XCTAssertEqual(copy, .fallback)
        XCTAssertEqual(CanonicalBusinessEngine.otherLeaveRemoveCopy, .fallback)
    }

    /// The store refuses whatever the screen did, and the leave stays booked.
    func testOfflineTheStoreRefusesSomeoneElsesLeaveAndKeepsIt() async throws {
        let store = HolidayStore()
        let cache = SmartCacheService()
        store.setSmartCache(cache)
        let leave = try approvedLeave()
        store.bookings = [leave]
        cache.isOnline = false
        defer { cache.isOnline = true }
        let result = await store.deleteBooking(leave)
        XCTAssertEqual(result, .refused(OfflinePolicy.onlineOnlyMessage))
        XCTAssertEqual(store.errorMessage, OfflinePolicy.onlineOnlyMessage)
        XCTAssertEqual(store.bookings, [leave])
    }

    /// Your own leave gets past the offline check: with no backend here it stops at the next one.
    func testOfflineYourOwnLeaveIsNotBlocked() async throws {
        let store = HolidayStore()
        let cache = SmartCacheService()
        store.setSmartCache(cache)
        let leave = try approvedLeave()
        store.bookings = [leave]
        cache.isOnline = false
        defer { cache.isOnline = true }
        let result = await store.deleteBooking(leave, action: .annualLeaveRemoveOwn)
        XCTAssertEqual(result, .refused(HolidayStore.notSavedMessage))
    }

    /// Only the queued action may use the write Firestore keeps; the other is a transaction the server must answer.
    func testSomeoneElsesLeaveNeverUsesTheQueuedWrite() throws {
        let store = try source("Core/HolidayStore.swift")
        let branch = try XCTUnwrap(store.range(of: "if OfflinePolicy.availability(action) == .allowedOffline {"))
        let queued = try XCTUnwrap(store.range(of: "fb.deleteHolidayBooking("))
        let online = try XCTUnwrap(store.range(of: "fb.deleteHolidayBookingOnline("))
        XCTAssertLessThan(branch.lowerBound, queued.lowerBound)
        XCTAssertLessThan(queued.lowerBound, online.lowerBound)
        XCTAssertEqual(occurrences(of: "fb.deleteHolidayBooking(", in: store), 1)

        let backend = try source("FirebaseBackend.swift")
        let start = try XCTUnwrap(backend.range(of: "func deleteHolidayBookingOnline("))
        let body = backend[start.upperBound...].prefix(1400)
        XCTAssertTrue(body.contains("runTransaction"))
        XCTAssertFalse(body.contains("LeaveWriteAck.run"))
    }

    /// Every way in: only My leave names itself as own; the team lists and the person's calendar carry the policy.
    func testEveryWayIn() throws {
        let mine = try source("Views/HolidayView.swift")
        let team = try source("Views/OperativeAnnualLeaveViews.swift")
        let tasks = try source("Views/TasksDetailView.swift")
        XCTAssertEqual(occurrences(of: "action: .annualLeaveRemoveOwn", in: mine), 1)
        for text in [team, tasks] {
            XCTAssertFalse(text.contains("annualLeaveRemoveOwn"))
        }
        XCTAssertEqual(occurrences(of: ".offlinePolicy(.annualLeaveRemoveForOther", in: team), 4,
                       "approved list, booked list, upcoming list, day button")

        // Accepting a cancellation: a refusal stops before the person is told their leave was removed.
        for text in [mine, team, tasks] {
            let start = try XCTUnwrap(text.range(of: "let removed = await holidayStore.deleteBooking(request)"))
            let after = text[start.upperBound...]
            let refused = try XCTUnwrap(after.range(of: "if case .refused(let message) = removed {"))
            let notice = try XCTUnwrap(after.range(of: "notifyAnnualLeaveCancellationAnswered("))
            XCTAssertLessThan(refused.lowerBound, notice.lowerBound)
        }
    }

    /// Removed from the Approved list: the person hears it too, once it is removed.
    func testTheApprovedListTellsThePerson() throws {
        let team = try source("Views/OperativeAnnualLeaveViews.swift")
        let list = team[try XCTUnwrap(team.range(of: "struct OperativeAnnualLeaveApprovedListView")).lowerBound...]
            .prefix(upTo: try XCTUnwrap(team.range(of: "struct OperativeAnnualLeaveRequestsListView")).lowerBound)
        let removed = try XCTUnwrap(list.range(of: "let result = await holidayStore.deleteBooking(booking)"))
        let refused = try XCTUnwrap(list.range(of: "if case .refused(let message) = result {"))
        let notice = try XCTUnwrap(list.range(of: "notifyAnnualLeaveCancelledByManager("))
        XCTAssertLessThan(removed.lowerBound, refused.lowerBound)
        XCTAssertLessThan(refused.lowerBound, notice.lowerBound)
    }

    /// Owner 26 Dec: removed leave and an accepted cancellation are told by the app notice, never by email.
    func testRemovedLeaveIsNeverEmailed() throws {
        let service = try source("Core/NotificationService.swift")
        let start = try XCTUnwrap(service.range(of: "func notifyAnnualLeaveCancelledByManager("))
        let body = service[start.lowerBound...]
            .prefix(upTo: try XCTUnwrap(service.range(of: "private func annualLeaveDateText(bookingId")).lowerBound)
        XCTAssertTrue(body.contains("holidayCancelledByManagerNotice"))
        XCTAssertTrue(body.contains("holidayDecisionNotice"), "an accepted cancellation too")
        XCTAssertFalse(body.contains("AppEmailClient"))
        XCTAssertFalse(try source("Core/AppEmailClient.swift").contains("leave_cancelled"))
    }

    /// Changed leave is told in a row of its own (`changedAtMs`); booked leave keeps the id it always had. Only another day
    /// part is told, and only once the server has taken it.
    func testAChangeSaysWhenItWasMade() throws {
        let team = try source("Views/OperativeAnnualLeaveViews.swift")
        XCTAssertEqual(occurrences(of: "notifyAnnualLeaveBookingConfirmation(", in: team), 1, "booked for somebody")
        let change = team[try XCTUnwrap(team.range(of: "private func saveBookingChange() async")).lowerBound...]
        let compared = try XCTUnwrap(change.range(of: "let slotChanged = booking.timeSlot != changeSlot"))
        let saved = try XCTUnwrap(change.range(of: "try await holidayStore.saveBooking(booking)"))
        let told = try XCTUnwrap(change.range(of: "notifyAnnualLeaveSlotChangedWhenSynced("))
        XCTAssertLessThan(compared.lowerBound, saved.lowerBound)
        XCTAssertLessThan(saved.lowerBound, told.lowerBound)
        XCTAssertTrue(change.contains("if slotChanged, leaveProfileUser?.isGhost != true"))
        XCTAssertTrue(change[told.lowerBound...].prefix(220).contains("pendingSync: holidayStore.isPendingSync(booking)"))
        let service = try source("Core/NotificationService.swift")
        XCTAssertTrue(service.contains("if let changedAt { input[\"changedAtMs\"] = "))
    }

    /// A change the server has not answered yet is held, also over a restart; one kept by an older version still reads.
    func testAChangeWaitsForTheServer() throws {
        let leave = try approvedLeave()
        let notice = DeferredLeaveNotice(
            entityId: leave.documentId, organizationId: leave.organizationId, bookingId: leave.id, requesterUserId: "U1",
            requesterName: "", startDate: leave.startDate, endDate: leave.endDate, assignedManagerUserId: nil,
            cancellation: false, changedLeave: leave, changedAt: Date(timeIntervalSince1970: 1_797_000_000)
        )
        let kept = try JSONDecoder().decode(DeferredLeaveNotice.self, from: JSONEncoder().encode(notice))
        XCTAssertEqual(kept.changedLeave?.documentId, leave.documentId)
        XCTAssertEqual(kept.changedLeave?.timeSlot, leave.timeSlot)
        XCTAssertEqual(kept.changedAt, notice.changedAt)

        let queue = DeferredLeaveNoticeQueue.shared
        _ = queue.take(entityId: leave.documentId, organizationId: leave.organizationId)
        queue.enqueue(notice)
        XCTAssertEqual(queue.take(entityId: leave.documentId, organizationId: leave.organizationId).count, 1)
        XCTAssertTrue(queue.take(entityId: leave.documentId, organizationId: leave.organizationId).isEmpty)
    }
}
