import XCTest
@testable import Project_Planner

/// RULEBOOK 1.149.0 §5 (owner 23 Dec): what a dismissed warning is called, in the question and in the admins' notice.
@MainActor
final class WarningDismissWordsTests: XCTestCase {
    private let day = CanonicalBusinessEngine.date(fromDayKey: "2026-11-17")! // a Tuesday

    private func entry(_ job: String, _ site: String, _ start: Int, _ end: Int) -> Warning.ClashTimelineEntry {
        Warning.ClashTimelineEntry(
            bookingId: UUID(), managerBookingId: nil, jobNumber: job, siteName: site, isSmallWorks: false,
            locationLabel: "\(job) – \(site)", timeLabel: "", startMinutes: start, endMinutes: end, hoursLabel: ""
        )
    }

    private func clash() -> Warning {
        let entries = [entry("C1", "Mill", 450, 720), entry("C2", "Dock", 570, 840)]
        return Warning(
            resolutionKey: "op-clash-a-b", type: .operativeBookingClash, title: "Operative booking clash", message: "m",
            severity: .high, occurrenceDate: day,
            operativeClash: Warning.OperativeClashWarningDetails(
                operativeId: UUID(), operativeName: "Bo Bell", date: day,
                bookingAId: entries[0].bookingId, bookingBId: entries[1].bookingId,
                entryA: entries[0], entryB: entries[1],
                overlapMinutes: 150, overlapSummary: "", overlapDetail: "", entries: entries, pairs: nil
            )
        )
    }

    private func unbooked(_ key: String, _ name: String) -> Warning {
        Warning(
            resolutionKey: key, type: .unbookedLabour, title: "Unbooked labour", message: "\(name) is not booked.",
            severity: .high, occurrenceDate: day,
            unbookedLabour: Warning.UnbookedLabourWarningDetails(date: day, names: ["\(name) (missing 8h)"], personKeys: [key])
        )
    }

    func testAClashReadsTheHoursItOverlaps() {
        XCTAssertEqual(
            clash().removalNotificationDetail,
            "Bo Bell on Tue 17 Nov 2026: Operative booking clash. C1 (Mill) · C2 (Dock). 2.5h overlap."
        )
    }

    func testAnUnbookedDayNamesThePeopleOnceAndEveryRowsKeyIsCovered() throws {
        let rows = [unbooked("u-ann", "Ann Able"), unbooked("u-bo", "Bo Bell")]
        let request = try XCTUnwrap(rows[0].dismissRequest(unbookedRows: rows))
        XCTAssertEqual(request["keys"] as? [String], ["u-ann", "u-bo"])
        let notice = try XCTUnwrap(CanonicalBusinessEngine.warningRemovedNotice(actorName: "Mo Manager", request: request))
        XCTAssertEqual(notice.title, "Warning dismissed by Mo Manager")
        XCTAssertEqual(
            notice.message,
            "Mo Manager dismissed an unbooked labour warning. Dismissed warnings do not reappear.\n\n"
                + "Unbooked labour on Tue 17 Nov 2026: Ann Able, Bo Bell. 2 people are not booked."
        )
        XCTAssertEqual(notice.relatedId, "u-ann")
    }

    func testOneDismissalIsOneNoticeAndABlankNameReadsSomeone() throws {
        let request = try XCTUnwrap(clash().dismissRequest())
        let first = CanonicalBusinessEngine.warningRemovedNotice(actorName: "", request: request)
        XCTAssertEqual(first?.title, "Warning dismissed by Someone")
        XCTAssertNotNil(first?.dedupeKey)
        XCTAssertEqual(first, CanonicalBusinessEngine.warningRemovedNotice(actorName: "", request: request))
    }

    func testHoursNotBookedAreNeverWrittenWithAPointNought() {
        let row = Warning(
            resolutionKey: "leave-cover-1", type: .annualLeave, title: "Half day not booked", message: "Ann is off PM.",
            severity: .medium, occurrenceDate: day,
            annualLeave: Warning.AnnualLeaveWarningDetails(
                kind: "leave_cover", personName: "Ann Able", missingRanges: ["07:30–11:30"], missingHours: 4
            )
        )
        XCTAssertEqual(
            row.removalNotificationDetail,
            "Ann Able on Tue 17 Nov 2026: Half day not booked. Missing 07:30–11:30 (4h). Ann is off PM."
        )
    }

    func testAnExpiredQualificationIsStoredUnderTheRulebooksKey() throws {
        let write = try XCTUnwrap(CanonicalBusinessEngine.qualificationDismissWriteFields(
            operativeId: "O1", qualificationId: "Q1", expiryDayKey: "2026-11-01", dismissedByUserId: "me"
        ))
        XCTAssertEqual(write.documentId, "qual|O1|Q1|2026-11-01")
        XCTAssertEqual(write.fields["kind"] as? String, "qualification_expired")
        XCTAssertEqual(write.fields["expiryDayKey"] as? String, "2026-11-01")
        XCTAssertNil(CanonicalBusinessEngine.qualificationDismissWriteFields(
            operativeId: "O1", qualificationId: "Q1", expiryDayKey: "", dismissedByUserId: "me"
        ))
    }
}
