//
//  Rulebook1990PayMarkerTests.swift
//  RULEBOOK 1.99.0 §8 (the server's `payChangeMarker`, read only) and 1.100.0 §8 ("Changed by your line manager",
//  `timesheetReviewerChangesForPerson`). Every answer comes from the packed script; Swift only maps the draft.
//

import XCTest
import FirebaseFirestore
@testable import Project_Planner

@MainActor
final class Rulebook1990PayMarkerTests: XCTestCase {
    private let signedSeconds: TimeInterval = 1_763_400_000
    private let counterSeconds: TimeInterval = 1_763_500_000

    private func markedDraft(counterSigned: Bool) -> TimesheetDraft {
        var draft = TimesheetDraft()
        draft.operativeSignedAt = Date(timeIntervalSince1970: signedSeconds)
        if counterSigned { draft.managerSignedAt = Date(timeIntervalSince1970: counterSeconds) }
        let marker: [String: Any] = [
            "forSignedAtMs": signedSeconds * 1000,
            "forManagerSignedAtMs": counterSigned ? counterSeconds * 1000 : 0,
            "waitingFor": counterSigned ? "lineManager" : "person",
            "dayKeys": ["2025-11-17"],
            "source": "payRate",
            "sourceId": "r1",
            "markedAt": Timestamp(seconds: Int64(counterSeconds) + 10, nanoseconds: 0),
        ]
        draft.payChangeMarkerJSON = TimesheetPayChangeMarkerSupport.jsonText(fromStoredSheet: ["payChangeMarker": marker])
        return draft
    }

    func testMarkerAndReviewDecisionsArePassedAsStored() throws {
        var draft = markedDraft(counterSigned: false)
        draft.payrollLineReviews["op-b1"] = TimesheetPayrollLineReview(decision: .edited, revisedAmount: nil)
        let sheet = SignedTimesheetChangeInputs.sheet(draft, keys: [:])
        let marker = try XCTUnwrap(sheet["payChangeMarker"] as? [String: Any])
        XCTAssertEqual(marker["sourceId"] as? String, "r1")
        XCTAssertNotNil(marker["markedAt"] as? Double, "a stored Timestamp reads as epoch ms")
        XCTAssertEqual((sheet["payrollLineReviews"] as? [String: [String: Any]])?["op-b1"]?["decision"] as? String, "edited")
        XCTAssertTrue(SignedTimesheetChangeInputs.sheet(TimesheetDraft(), keys: [:])["payChangeMarker"] is NSNull)
    }

    func testListChangeFoldsTheMarkerAndBlocksExport() throws {
        let person = try XCTUnwrap(CanonicalBusinessEngine.signedTimesheetChangesWithPayMarker(
            nil, sheet: SignedTimesheetChangeInputs.sheet(markedDraft(counterSigned: false), keys: [:]), selfSigned: false
        ))
        XCTAssertTrue(person.waitingForPerson)
        XCTAssertTrue(person.payChangeMarked)
        let manager = try XCTUnwrap(CanonicalBusinessEngine.signedTimesheetChangesWithPayMarker(
            nil, sheet: SignedTimesheetChangeInputs.sheet(markedDraft(counterSigned: true), keys: [:]), selfSigned: false
        ))
        XCTAssertTrue(manager.waitingForLineManager)
        XCTAssertFalse(CanonicalBusinessEngine.signedTimesheetActions(manager).mayExport)
    }

    func testSelfSignedOrUnmarkedSheetIsUnchanged() {
        XCTAssertNil(CanonicalBusinessEngine.signedTimesheetChangesWithPayMarker(
            nil, sheet: SignedTimesheetChangeInputs.sheet(markedDraft(counterSigned: false), keys: [:]), selfSigned: true
        ))
        var unmarked = markedDraft(counterSigned: false)
        unmarked.payChangeMarkerJSON = nil
        XCTAssertNil(CanonicalBusinessEngine.signedTimesheetChangesWithPayMarker(
            nil, sheet: SignedTimesheetChangeInputs.sheet(unmarked, keys: [:]), selfSigned: false
        ))
    }

    func testReviewerChangeShowsForThePerson() throws {
        let signed: [String: Any] = ["seconds": Int(signedSeconds), "nanoseconds": 0]
        // Signed 07:00–19:00; the line manager shortened it to 07:00–16:00.
        let signedBooking: [String: Any] = [
            "date": ["seconds": 1_763_337_600, "nanoseconds": 0],
            "operativeId": "op1",
            "projectId": "J1",
            "timeSlot": "CUSTOM_HOURS",
            "workStartTime": "07:00",
            "workEndTime": "19:00",
            "status": "Confirmed",
        ]
        var edited = signedBooking
        edited["workEndTime"] = "16:00"
        let after = CanonicalBusinessEngine.timesheetReviewBookingDocument(collection: "bookings", id: "b1", data: edited)
        let record = try XCTUnwrap(CanonicalBusinessEngine.timesheetReviewerBookingEditRecord(
            sheet: ["operativeSignedAt": signed], collection: "bookings", bookingId: "b1", after: after, deleted: false,
            editedBy: "lm", before: CanonicalBusinessEngine.timesheetReviewerEditBefore(data: signedBooking, deleted: false)
        ))
        let details = CanonicalBusinessEngine.timesheetReviewerChangesForPerson(
            sheet: ["operativeSignedAt": signed, "reviewerBookingEdits": [record.key: record.value]],
            liveBookings: [],
            jobs: [["id": "J1", "jobNumber": "J-1", "name": "Site"]],
            roster: [["id": "lm", "firstName": "Pat", "surname": "Lee"]],
            timeZone: "Europe/London"
        )
        XCTAssertEqual(details.heading, "Changed by your line manager")
        XCTAssertEqual(details.rows.count, 1)
        XCTAssertEqual(details.rows.first?.chipLabel, "Changed")
        XCTAssertNotNil(details.rows.first?.beforeText, "the record's before-values are shown, struck through")
    }
}
