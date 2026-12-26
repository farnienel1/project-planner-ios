import XCTest
@testable import Project_Planner

/// RULEBOOK §2 `annual_leave.change_slot`, `annual_leave.cancel_request` (owner decision 14 Dec): changing your own leave
/// between full and half day, and asking to cancel it, need a connection and are never kept for later. A new request
/// and removing your own leave still wait for the signal.
@MainActor
final class OwnLeaveChangeOnlineOnlyTests: XCTestCase {
    private func offlineStore(with leave: HolidayBooking) -> (HolidayStore, SmartCacheService) {
        let store = HolidayStore()
        let cache = SmartCacheService()
        store.setSmartCache(cache)
        store.bookings = [leave]
        cache.isOnline = false
        return (store, cache)
    }

    private func leave() throws -> HolidayBooking {
        let day = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-02"))
        return HolidayBooking(
            organizationId: "TEST-ORG", userId: "TEST-u", startDate: day, endDate: day, status: .approved, timeSlot: .morning
        )
    }

    func testTheRulebookTable() {
        XCTAssertEqual(OfflinePolicy.availability(.annualLeaveChangeSlot), .onlineOnly)
        XCTAssertEqual(OfflinePolicy.availability(.annualLeaveCancelRequest), .onlineOnly)
        XCTAssertEqual(OfflinePolicy.availability(.annualLeaveRequest), .allowedOffline)
        XCTAssertEqual(OfflinePolicy.availability(.annualLeaveRemoveOwn), .allowedOffline)
    }

    func testOfflineAChangeOfDayIsRefusedAndNothingIsQueued() async throws {
        let booked = try leave()
        let (store, cache) = offlineStore(with: booked)
        defer { cache.isOnline = true }
        let queuedBefore = OfflineOutboxStore.shared.entries.count
        var changed = booked
        changed.timeSlot = .fullDay
        do {
            try await store.saveBooking(changed)
            XCTFail("the change must be refused")
        } catch {
            XCTAssertEqual(error.localizedDescription, OfflinePolicy.onlineOnlyMessage)
        }
        XCTAssertEqual(store.bookings, [booked])
        XCTAssertEqual(OfflineOutboxStore.shared.entries.count, queuedBefore)
    }

    func testOfflineAskingToCancelIsRefusedWithTheReason() async throws {
        let booked = try leave()
        let (store, cache) = offlineStore(with: booked)
        defer { cache.isOnline = true }
        let queuedBefore = OfflineOutboxStore.shared.entries.count
        await store.requestCancellation(booked, by: "TEST-u")
        XCTAssertEqual(store.errorMessage, OfflinePolicy.onlineOnlyMessage)
        XCTAssertEqual(store.bookings, [booked])
        XCTAssertEqual(OfflineOutboxStore.shared.entries.count, queuedBefore)
    }

    /// Somebody removed the leave while the sheet was open: the change is refused, the record is not written back.
    func testAChangeToLeaveThatIsGoneIsRefused() async throws {
        let store = HolidayStore()
        var changed = try leave()
        changed.timeSlot = .fullDay
        do {
            try await store.saveBooking(changed)
            XCTFail("the change must be refused")
        } catch {
            XCTAssertEqual(error.localizedDescription, HolidayStore.notSavedMessage)
        }
        XCTAssertTrue(store.bookings.isEmpty)
    }
}
