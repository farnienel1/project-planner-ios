import PDFKit
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.194.2 §25 on the iPhone (owner, 26 Dec): the overtime report's PDF, the Overtime page and the line manager's
/// review read the overtime's own start and finish, before and after the normal day as two lines. Working day 07:00–16:00,
/// booked 06:15–20:00 at ×1.5: 06:15–07:00 is 0.75h and 16:00–20:00 is 4h. Every time and figure is the packed script's
/// (`payeOvertimeLines`, `overtimeLineDetailText`, `overtimePartLines`, `overtimeRequestPartLines`, `overtimeReportRows`);
/// these tests lock what Swift hands it and reads back.
@MainActor
final class OvertimeOwnTimesTests: XCTestCase {
    private let range = (start: "2026-11-01", end: "2026-11-30")
    private let both = ["06:15–07:00 · 0.75h × 1.5 = 1.13h", "16:00–20:00 · 4h × 1.5 = 6h"]

    override func setUp() {
        super.setUp()
        OrganizationRulebookContext.update(from: Organization(firestoreDocumentId: "TEST-ORG-1194", name: "TEST-Company 1194"))
    }

    override func tearDown() {
        OrganizationRulebookContext.update(from: nil)
        super.tearDown()
    }

    private func policy(end: String) -> [String: Any] {
        [
            "countryCode": "GB",
            "payrollTimePolicy": [
                "standardDayStart": "07:00", "standardDayEnd": end, "unpaidBreakMinutes": 30,
                "breakWindowStart": "12:00", "breakWindowEnd": "12:30", "weekdayOutsideStandardMultiplier": 1.5,
                "saturday": ["allHoursAtMultiplierMode": true, "allHoursMultiplier": 1.5] as [String: Any],
                "sunday": ["allHoursAtMultiplierMode": true, "allHoursMultiplier": 2, "sameAsSaturday": false] as [String: Any],
            ] as [String: Any],
        ]
    }

    private func booking(_ id: String, _ dayKey: String, _ start: String, _ end: String, rate: Double? = nil) -> OvertimeBookingInput {
        OvertimeBookingInput(
            id: id, collection: "bookings", personId: "TEST-sam", dayKey: dayKey, timeSlot: "CUSTOM_HOURS",
            workStartTime: start, workEndTime: end, isBreakRemoved: false, otMultiplierOverride: rate, status: "Confirmed",
            jobId: "TEST-job-1", jobNumber: "J-1", jobName: "TEST Site"
        )
    }

    private func lines() -> [OvertimeLine] {
        CanonicalBusinessEngine.payeOvertimeLines(
            personIds: ["TEST-sam"],
            bookings: [booking("TEST-B1", "2026-11-06", "06:15", "20:00"), booking("TEST-B2", "2026-11-09", "07:00", "18:00")],
            organization: policy(end: "16:00"), range: range, reviews: [], requests: []
        )
    }

    private func savedReport() throws -> OvertimeReportRecord {
        let snapshot = try XCTUnwrap(CanonicalBusinessEngine.overtimeReportSnapshot(
            userId: "TEST-sam", userName: "TEST Sam", companyName: "TEST-Co", rangeStart: range.start, rangeEnd: range.end,
            lines: lines(), generatedBy: "TEST-sam"
        ))
        return try XCTUnwrap(CanonicalBusinessEngine.parseOvertimeReportDocument(docId: "TEST-REP", data: snapshot))
    }

    // MARK: The Overtime page

    func testALineReadsTheOvertimesOwnTimesBeforeAndAfterTheDay() throws {
        let lines = lines()
        XCTAssertEqual(lines.count, 2)
        let parts = try XCTUnwrap(lines[0].figures?.parts)
        XCTAssertEqual(parts.map(\.start), ["06:15", "16:00"])
        XCTAssertEqual(parts.map(\.end), ["07:00", "20:00"])
        XCTAssertEqual(parts.map(\.clockHours), [0.75, 4])
        XCTAssertEqual(CanonicalBusinessEngine.overtimePartLines(lines[0].figures), both)
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeLineDetailText(lines[0], slotText: "Custom"),
            "Fri 6 Nov · overtime 06:15–07:00 + 16:00–20:00 · booked 06:15–20:00 · day 07:00–16:00"
        )
        XCTAssertEqual(lines[0].figures?.text, "4.75h × 1.5 = 7.13h", "one total for the booking, as before")

        // Overtime on one side of the day: its times in the words, no second line.
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeLineDetailText(lines[1], slotText: "Custom"),
            "Mon 9 Nov · overtime 16:00–18:00 · booked 07:00–18:00 · day 07:00–16:00"
        )
        XCTAssertEqual(CanonicalBusinessEngine.overtimePartLines(lines[1].figures), [])
        XCTAssertEqual(CanonicalBusinessEngine.overtimePartLines(nil), [])
    }

    func testALineWithNoFiguresReadsAsBefore() throws {
        var line = try XCTUnwrap(lines().first)
        line.figures = nil
        XCTAssertEqual(CanonicalBusinessEngine.overtimeLineDetailText(line, slotText: "Full day"), "Fri 6 Nov · 06:15–20:00")
        line.start = ""
        line.end = ""
        XCTAssertEqual(CanonicalBusinessEngine.overtimeLineDetailText(line, slotText: "Full day"), "Fri 6 Nov · Full day")
    }

    // MARK: The line manager's review

    func testARequestReadsTheTwoTimesItAsksFor() throws {
        let org = policy(end: "16:00")
        func parts(_ booked: OvertimeBookingInput, _ proposal: OvertimeAction, now: OvertimeBookingInput? = nil) throws -> [String] {
            let made = try XCTUnwrap(CanonicalBusinessEngine.overtimeRequestLineFields(
                booked, organization: org, proposal: proposal, personIds: ["TEST-sam"]
            ))
            return CanonicalBusinessEngine.overtimeRequestPartLines(made.line, booking: now ?? booked, organization: org)
        }
        let booked = booking("TEST-B1", "2026-11-06", "06:15", "20:00")
        XCTAssertEqual(try parts(booked, .keep), both)
        XCTAssertEqual(
            try parts(booked, .edit(start: "06:15", end: "19:00", multiplier: nil)),
            ["06:15–07:00 · 0.75h × 1.5 = 1.13h", "16:00–19:00 · 3h × 1.5 = 4.5h"]
        )
        XCTAssertEqual(try parts(booked, .strike), [])
        XCTAssertEqual(try parts(booked, .keep, now: booking("TEST-B1", "2026-11-06", "06:15", "21:00")), [], "the booking moved")
        // Asking for the organisation's rate on a booking with its own: the rate is sent as null, never left out.
        XCTAssertEqual(
            try parts(booking("TEST-B3", "2026-11-06", "06:15", "20:00", rate: 2), .edit(start: "06:15", end: "20:00", multiplier: nil)),
            both
        )
        let line = try XCTUnwrap(CanonicalBusinessEngine.overtimeRequestLineFields(booked, organization: org, proposal: .keep, personIds: nil)).line
        XCTAssertEqual(CanonicalBusinessEngine.overtimeRequestPartLines(line, booking: nil, organization: org), [])
    }

    // MARK: The report

    func testTheReportHasARowBeforeAndARowAfterTheDay() throws {
        let report = try savedReport()
        let rows = try XCTUnwrap(CanonicalBusinessEngine.overtimeReportRows(report.raw, organization: policy(end: "16:00")))
        XCTAssertEqual(rows.table.map(\.bookingId), ["TEST-B1", "TEST-B1", "TEST-B2"])
        XCTAssertEqual(rows.table.map(\.time), ["06:15–07:00", "16:00–20:00", "16:00–18:00"])
        XCTAssertEqual(rows.table.map(\.overtime), ["0.75h × 1.5 = 1.13h", "4h × 1.5 = 6h", "2h × 1.5 = 3h"])
        XCTAssertEqual(rows.total, "Total overtime: 10.13h")

        // The organisation not read yet: the booking's times, as before, and the same total.
        let before = try XCTUnwrap(CanonicalBusinessEngine.overtimeReportRows(report.raw))
        XCTAssertEqual(before.table.map(\.time), ["06:15–20:00", "07:00–18:00"])
        XCTAssertEqual(before.total, rows.total)

        // Working hours that no longer give the saved figures: the booking's times, and named so.
        let moved = try XCTUnwrap(CanonicalBusinessEngine.overtimeReportRows(report.raw, organization: policy(end: "17:00")))
        XCTAssertEqual(moved.table.map(\.time), ["Booked 06:15–20:00", "Booked 07:00–18:00"])
        XCTAssertEqual(moved.table.map(\.overtime), before.table.map(\.overtime))
    }

    func testThePDFPrintsTheOvertimesOwnTimes() throws {
        var organization = Organization(firestoreDocumentId: "TEST-ORG-1194", name: "TEST-Company 1194")
        organization.payrollPolicyStateJSON = PayrollTimePolicyCatalog.payrollStateJSON(fromOrganizationData: policy(end: "16:00"))
        let url = try XCTUnwrap(OvertimeReportPDF.makeFile(report: savedReport(), logo: nil, users: [], organization: organization))
        defer { try? FileManager.default.removeItem(at: url) }
        let text = try XCTUnwrap(PDFDocument(url: url)?.string)
        XCTAssertTrue(text.contains("06:15–07:00"), text)
        XCTAssertTrue(text.contains("16:00–20:00"), text)
        XCTAssertFalse(text.contains("06:15–20:00"), text)
        XCTAssertTrue(text.contains("10.13h"), text)
    }

    // MARK: Generate while the range is still running (owner, 26 Dec: "Add the warning")

    func testTheWarningBeforeAReportOfAPeriodStillRunning() throws {
        let running = try XCTUnwrap(CanonicalBusinessEngine.overtimeReportEarlyWarning(rangeEnd: "2026-11-25", todayKey: "2026-11-24"))
        XCTAssertEqual(running.title, "This period hasn't ended yet")
        XCTAssertEqual(running.message, "It runs to Wed 25 Nov. Overtime worked or changed after now won't be in this report.")
        XCTAssertEqual(running.confirm, "Generate anyway")
        XCTAssertEqual(running.cancel, "Cancel")
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeReportEarlyWarning(rangeEnd: "2026-11-25", todayKey: "2026-11-25"), running,
            "the last day is not over"
        )
        XCTAssertNil(CanonicalBusinessEngine.overtimeReportEarlyWarning(rangeEnd: "2026-11-25", todayKey: "2026-11-26"))
    }
}
