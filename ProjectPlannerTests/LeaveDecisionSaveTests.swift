import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.190.0 §9 (owner 26 Dec): two managers decide the same leave request. The first decision stands; the second one is
/// not written and says so.
@MainActor
final class LeaveDecisionSaveTests: XCTestCase {
    private func instant(_ dayKey: String) throws -> Timestamp {
        Timestamp(date: try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: dayKey)))
    }

    private func document(_ status: String, end: String = "2026-12-08", _ more: [String: Any] = [:]) throws -> [String: Any] {
        let row: [String: Any] = [
            "userId": "TEST-U", "status": status, "timeSlot": "FULL DAY",
            "startDate": try instant("2026-12-07"), "endDate": try instant(end),
        ]
        return row.merging(more) { _, new in new }
    }

    private func state(
        _ action: LeaveDecisionSave.Action, _ stored: [String: Any]?, sentBefore: Bool = false
    ) -> LeaveDecisionSave.State? {
        LeaveDecisionSave.state(
            action, approverUid: "TEST-ME", documentId: "TEST-L1", stored: stored,
            seen: ["startDayKey": "2026-12-07", "endDayKey": "2026-12-08", "timeSlot": "FULL DAY"], sentBefore: sentBefore
        )
    }

    override func setUp() async throws {
        OrganizationRulebookContext.update(from: nil)
    }

    func testTheFirstDecisionStands() throws {
        XCTAssertEqual(state(.approve, try document("pending")), .open)
        XCTAssertEqual(state(.decline, try document("approved", ["approvedByUserId": "TEST-OTHER"])), .closed)
        XCTAssertEqual(state(.approve, try document("approved", ["approvedByUserId": "TEST-ME"])), .made, "their own, whose answer was lost")
        XCTAssertEqual(state(.approve, nil), .closed, "withdrawn")
        XCTAssertEqual(state(.approve, try document("pending", end: "2026-12-09")), .closed, "other days than on the screen")
    }

    func testAnAnswerToACancellationNeedsOneThatStillWaits() throws {
        let asked = try document("approved", ["cancellationRequestedAt": Timestamp(seconds: 1_790_000_000, nanoseconds: 0)])
        XCTAssertEqual(state(.approveCancellation, asked), .open)
        XCTAssertEqual(state(.keepBooking, asked), .open)
        XCTAssertEqual(state(.keepBooking, try document("approved")), .closed)
        XCTAssertEqual(state(.approveCancellation, nil), .closed)
        XCTAssertEqual(state(.approveCancellation, nil, sentBefore: true), .made)
    }

    func testTheSecondManagerIsToldAndTheDaysOnTheScreenAreCompared() throws {
        XCTAssertEqual(
            LeaveDecisionSave.closedMessage,
            "This request was already decided or changed by somebody else. Your decision was not saved. Look at it again."
        )
        let day = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-12-07"))
        let booking = HolidayBooking(organizationId: "TEST-ORG", userId: "TEST-U", startDate: day, endDate: day, status: .pending)
        XCTAssertEqual(LeaveDecisionSave.seen(booking), ["startDayKey": "2026-12-07", "endDayKey": "2026-12-07", "timeSlot": "FULL DAY"])
    }

    /// The server saved the decision and its answer was lost: the request is looked up, and only their own decision found on
    /// it counts as saved.
    func testALostAnswerIsLookedUp() async throws {
        func decide(sent: Bool, _ error: NSError, found copy: ServerCopy) async -> (saved: Bool, looks: Int) {
            var looks = 0
            do {
                try await LeaveDecisionSave.answered(
                    write: { attempt in
                        attempt.value = sent
                        throw error
                    },
                    look: {
                        looks += 1
                        return copy
                    },
                    isMade: { copy in self.state(.approve, copy.state == .found ? copy.fields : nil, sentBefore: true) == .made }
                )
                return (true, looks)
            } catch {
                return (false, looks)
            }
        }
        let lost = NSError(domain: "TEST-network", code: 14)
        let mine = ServerCopy(state: .found, fields: try document("approved", ["approvedByUserId": "TEST-ME"]))
        let saved = await decide(sent: true, lost, found: mine)
        XCTAssertTrue(saved.saved)
        XCTAssertEqual(saved.looks, 1)

        let waiting = await decide(sent: true, lost, found: ServerCopy(state: .found, fields: try document("pending")))
        XCTAssertFalse(waiting.saved)
        let unknown = await decide(sent: true, lost, found: ServerCopy(state: .unreached))
        XCTAssertFalse(unknown.saved, "nothing is claimed that nobody saw")
        let neverSent = await decide(sent: false, lost, found: mine)
        XCTAssertFalse(neverSent.saved)
        XCTAssertEqual(neverSent.looks, 0)
        let refused = await decide(sent: true, NSError(domain: LeaveDecisionSave.refusalDomain, code: 409), found: mine)
        XCTAssertFalse(refused.saved, "somebody else was first")
        XCTAssertEqual(refused.looks, 0)
    }

    /// A second tap while the answer is awaited sends nothing: it would be told that somebody else already decided.
    func testASecondTapWaitsForTheAnswer() async throws {
        let store = HolidayStore()
        func request(_ asksToCancel: Bool) -> HolidayBooking {
            var booking = HolidayBooking(
                organizationId: "TEST-org", userId: "U", operativeId: nil, startDate: Date(timeIntervalSince1970: 1_800_000_000),
                endDate: Date(timeIntervalSince1970: 1_800_000_000), status: asksToCancel ? .approved : .pending, timeSlot: .fullDay,
                approvedByUserId: nil
            )
            if asksToCancel { booking.cancellationRequestedAt = Date(timeIntervalSince1970: 1_790_000_000) }
            return booking
        }
        let leave = request(false), other = request(false), cancellation = request(true)
        // Every way a decision ends, here without a connection to send it on: the buttons are back.
        let decisions: [(HolidayBooking, () async -> Void)] = [
            (leave, { await store.approveBooking(leave, approvedByUserId: "M") }),
            (leave, { await store.rejectBooking(leave, rejectedByUserId: "M") }),
            (cancellation, { await store.deleteBooking(cancellation) }),
            (cancellation, { await store.refuseCancellation(cancellation) }),
        ]
        for (booking, decide) in decisions {
            XCTAssertFalse(store.isDeciding(booking))
            XCTAssertTrue(store.beginDecision(booking))
            XCTAssertTrue(store.isDeciding(booking))
            XCTAssertFalse(store.beginDecision(booking), "the second tap")
            XCTAssertFalse(store.isDeciding(other), "another request can be decided")
            await decide()
            XCTAssertFalse(store.isDeciding(booking))
        }

        // Each place that sends a decision asks first; removing somebody's approved leave from their list is the fifth.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for (name, places) in [("HolidayView", 2), ("TasksDetailView", 2), ("OperativeAnnualLeaveViews", 5)] {
            let text = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/\(name).swift"), encoding: .utf8)
            XCTAssertEqual(text.components(separatedBy: "holidayStore.beginDecision(").count - 1, places, name)
            XCTAssertTrue(text.contains("holidayStore.isDeciding("), name)
        }
    }

    /// Online only: offline nothing is written or kept for later, and the request stays as it was.
    func testOfflineADecisionIsRefused() async throws {
        XCTAssertFalse(OfflinePolicy.isEnabled(.annualLeaveApproval, isOnline: false))
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let views = ["HolidayView", "TasksDetailView", "OperativeAnnualLeaveViews"]
        for name in views {
            let text = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/\(name).swift"), encoding: .utf8)
            // Each decision that was not saved stops before anybody is told of it.
            let decisions = text.components(separatedBy: "holidayStore.approveBooking(").count + text.components(separatedBy: "holidayStore.rejectBooking(").count - 2
            XCTAssertGreaterThan(decisions, 0)
            XCTAssertGreaterThanOrEqual(text.components(separatedBy: "if case .refused(let message) = result {").count - 1, decisions, name)
        }
    }
}
