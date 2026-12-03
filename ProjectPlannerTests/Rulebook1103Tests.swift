//
//  Rulebook1103Tests.swift
//  RULEBOOK 1.103.0 §7 (owner decision 2 Dec, (d) = yes; web `canonical.test.ts` "1.103.0"): a pay change alone that
//  waits for the line manager keeps the last signed figures in reports, labelled "Awaiting line manager approval —
//  showing last signed figures" (weekly report check line) / "Awaiting line manager approval" (Payrun Snapshot cell).
//  The iOS part is plumbing only: `RulebookSignedTimesheetChange.reportArgument` carries the booking-change ids and pay
//  signals to `weeklyReportPayRows` / `payrunSnapshotRows` (as web `reportChangeFields`). Every answer comes from the
//  packed script.
//

import XCTest
@testable import Project_Planner

@MainActor
final class Rulebook1103Tests: XCTestCase {
    /// What `signedTimesheetBookingChanges` (folded with the pay marker) gives a signed-off sheet whose pay alone changed.
    private func payChangeJSON(
        waitingFor: String = "lineManager",
        changedBookingIds: [String] = [],
        payChangedBookingIds: [String] = ["b02"],
        payChangeMarked: Bool = false
    ) -> [String: Any] {
        [
            "changed": true, "exported": false, "reopened": true, "waitingFor": waitingFor, "basis": "fingerprint",
            "changedBookingIds": changedBookingIds, "addedBookingIds": [] as [String], "removedBookingIds": [] as [String],
            "lateExtrasWaiting": false, "bookingsChanged": true, "snapshotGapBookingIds": [] as [String],
            "snapshotGapOnly": false, "signedEntriesChanged": false,
            "payChangedBookingIds": payChangedBookingIds, "payChangeMarked": payChangeMarked,
        ]
    }

    private func change(_ json: [String: Any]) throws -> RulebookSignedTimesheetChange {
        try XCTUnwrap(RulebookSignedTimesheetChange(json: json))
    }

    // MARK: The rule, through the script

    func testRulebookIsAtLeast1103() {
        XCTAssertTrue(CanonicalBusinessEngine.exportNames().contains("timesheetPayChangeKeepsSignedFigures"))
    }

    // MARK: The report argument

    func testReportArgumentCarriesTheBookingIdsAndPaySignals() throws {
        let pay = try change(payChangeJSON(payChangedBookingIds: ["b02"], payChangeMarked: true))
        let argument = pay.reportArgument
        XCTAssertEqual(argument["changedBookingIds"] as? [String], [])
        XCTAssertEqual(argument["addedBookingIds"] as? [String], [])
        XCTAssertEqual(argument["removedBookingIds"] as? [String], [])
        XCTAssertEqual(argument["snapshotGapBookingIds"] as? [String], [])
        XCTAssertEqual(argument["payChangedBookingIds"] as? [String], ["b02"])
        XCTAssertEqual(argument["payChangeMarked"] as? Bool, true)
        // Exact parity with web `reportChangeFields`, which does not carry it.
        XCTAssertNil(argument["payChangeMarkerChangedBack"])
        XCTAssertEqual(Set(argument.keys), [
            "reopened", "changed", "exported", "waitingFor", "snapshotGapOnly", "lateExtrasWaiting", "bookingsChanged",
            "changedBookingIds", "addedBookingIds", "removedBookingIds", "snapshotGapBookingIds", "payChangedBookingIds",
            "payChangeMarked",
        ])
        XCTAssertEqual(argument["waitingFor"] as? String, "lineManager")
        XCTAssertEqual(argument["bookingsChanged"] as? Bool, true)
        XCTAssertTrue(JSONSerialization.isValidJSONObject(argument))

        let booking = try change(payChangeJSON(changedBookingIds: ["b01"]))
        XCTAssertEqual(booking.reportArgument["changedBookingIds"] as? [String], ["b01"])
    }

    func testThePayOnlyRuleReadsTheReportArgument() throws {
        func keeps(_ json: [String: Any]) throws -> Bool? {
            CanonicalBusinessEngine.callJSON("timesheetPayChangeKeepsSignedFigures", arguments: [try change(json).reportArgument]) as? Bool
        }
        XCTAssertEqual(try keeps(payChangeJSON()), true)
        XCTAssertEqual(try keeps(payChangeJSON(payChangedBookingIds: [], payChangeMarked: true)), true)
        XCTAssertEqual(try keeps(payChangeJSON(waitingFor: "person")), false)
        XCTAssertEqual(try keeps(payChangeJSON(changedBookingIds: ["b01"])), false)

        func waiting(_ json: [String: Any]) throws -> Any? {
            CanonicalBusinessEngine.callJSON("timesheetReportWaiting", arguments: [try change(json).reportArgument])
        }
        XCTAssertEqual(try waiting(payChangeJSON()) as? String, "lineManager")
        XCTAssertEqual(try waiting(payChangeJSON(waitingFor: "person")) as? String, "person")
        XCTAssertTrue(try waiting(payChangeJSON(changedBookingIds: ["b01"])) is NSNull)
    }

    func testTheFeedKeepsTheSignedWeekForAPayChangeAlone() throws {
        let pay = try change(payChangeJSON())
        XCTAssertEqual(CanonicalBusinessEngine.signedTimesheetChangeForReports(pay)?.bookingsChanged, false)
        let person = try change(payChangeJSON(waitingFor: "person"))
        XCTAssertEqual(CanonicalBusinessEngine.signedTimesheetChangeForReports(person)?.bookingsChanged, true)
        let combined = try change(payChangeJSON(changedBookingIds: ["b01"]))
        XCTAssertEqual(CanonicalBusinessEngine.signedTimesheetChangeForReports(combined)?.bookingsChanged, true)
    }

    // MARK: Weekly report check line

    private func weeklyReportInput(change: [String: Any]?, liveDayRate: Double) -> [String: Any] {
        let weekend: [String: Any] = ["allHoursAtMultiplierMode": false, "allHoursMultiplier": 2, "definedWindowStart": "07:30",
                                      "definedWindowEnd": "14:00", "countsAsStandardHours": 8, "outsideWindowMultiplier": 1.5, "breakPaid": true]
        var sunday = weekend
        sunday["sameAsSaturday"] = false
        let policy: [String: Any] = ["standardDayStart": "07:00", "standardDayEnd": "16:00", "unpaidBreakMinutes": 30,
                                     "breakWindowStart": "12:00", "breakWindowEnd": "12:30", "standardPaidHours": 8.5,
                                     "paidHoursDerived": true, "weekdayOutsideStandardMultiplier": 1.5,
                                     "saturday": weekend, "sunday": sunday]
        var sheet: [String: Any] = [
            "personId": "u-admin", "startDayKey": "2026-11-01", "endDayKey": "2026-11-15", "payrollLines": [] as [Any], "revision": 0,
            "sheet": ["operativeSignedAt": "2026-11-16T10:00:00Z", "operativeSignedByName": "Test Admin",
                      "operativeSignatureImageBase64": "x",
                      "managerSignedAt": "2026-11-16T12:00:00Z", "managerSignedByName": "LM", "managerSignatureImageBase64": "y",
                      "weeklyReportOverride": ["lines": [["id": "op-b02-normal", "date": "2026-11-02", "amount": 250,
                                                          "paidHours": 8.5, "days": 1, "isOvertime": false]],
                                               "priceWork": [] as [Any], "expenses": [] as [Any]]],
        ]
        if let change { sheet["change"] = change }
        return [
            "people": [["id": "u-admin", "name": "Test Admin", "role": "Admin User", "ids": ["u-admin"],
                        "user": ["id": "u-admin", "payBasis": "day", "dayRate": liveDayRate, "employmentType": "self_employed"],
                        "hasLineManager": true,
                        "paySubject": ["id": "u-admin", "email": "admin@x.com", "role": "admin", "adminAccess": true, "isActive": true]]],
            "bookings": [["id": "b02", "personId": "u-admin", "dayKey": "2026-11-02", "timeSlot": "CUSTOM_HOURS",
                          "workStartTime": "07:00", "workEndTime": "16:00", "status": "Confirmed", "jobId": "proj1",
                          "jobNumber": "C646", "jobName": "1 Carnaby Street", "locationKind": "project"]],
            "organization": policy,
            "payRateHistory": [["id": "h1", "userId": "u-admin", "dayRate": liveDayRate, "payBasis": "day",
                                "effectiveAt": "2026-01-01T00:00:00Z"]],
            "range": ["start": "2026-11-01", "end": "2026-11-15"],
            "timeZone": "Europe/London",
            "currency": "GBP",
            "showAllPay": true,
            "sheets": [sheet],
        ]
    }

    private func weeklyReport(_ change: RulebookSignedTimesheetChange?) throws -> [String: Any] {
        // The live rate (£300) differs from the signed figures (£250): the pay change the line manager has not approved.
        let input = weeklyReportInput(change: change?.reportArgument, liveDayRate: 300)
        return try XCTUnwrap(CanonicalBusinessEngine.callJSON("weeklyReportPayRows", arguments: [input]) as? [String: Any])
    }

    private func check(_ report: [String: Any]) -> [String: Any]? {
        ((report["people"] as? [[String: Any]])?.first)?["check"] as? [String: Any]
    }

    /// Every money figure of the report (grand total, each person's lines and totals, the check line's two totals).
    private func figures(_ report: [String: Any]) throws -> String {
        let people = (report["people"] as? [[String: Any]] ?? []).map { person -> [String: Any] in
            let check = person["check"] as? [String: Any]
            return [
                "lines": person["lines"] ?? NSNull(),
                "personTotal": person["personTotal"] ?? NSNull(),
                "invoiceTotal": check?["invoiceTotal"] ?? NSNull(),
                "reportTotal": check?["reportTotal"] ?? NSNull(),
            ]
        }
        let data = try JSONSerialization.data(
            withJSONObject: ["grandTotal": report["grandTotal"] ?? NSNull(), "people": people], options: [.sortedKeys]
        )
        return String(decoding: data, as: UTF8.self)
    }

    func testWeeklyReportLabelsAPayChangeWaitingForTheLineManagerAndKeepsTheFigures() throws {
        let approvalLabel = try XCTUnwrap(CanonicalBusinessEngine.constant("TIMESHEET_REPORT_AWAITING_APPROVAL_LABEL", as: String.self))
        let resignLabel = try XCTUnwrap(CanonicalBusinessEngine.constant("TIMESHEET_REPORT_AWAITING_RESIGN_LABEL", as: String.self))
        let none = try weeklyReport(nil)

        let pay = try weeklyReport(change(payChangeJSON()))
        XCTAssertTrue((check(pay)?["label"] as? String ?? "").hasPrefix("Timesheet: \(approvalLabel) · "), "\(check(pay)?["label"] ?? "nil")")
        XCTAssertEqual(check(pay)?["showingSignedFigures"] as? Bool, true)
        XCTAssertEqual(try figures(pay), try figures(none), "no figure changes until the line manager signs off again")

        let marked = try weeklyReport(change(payChangeJSON(payChangedBookingIds: [], payChangeMarked: true)))
        XCTAssertTrue((check(marked)?["label"] as? String ?? "").hasPrefix("Timesheet: \(approvalLabel) · "))
        XCTAssertEqual(try figures(marked), try figures(none))

        let person = try weeklyReport(change(payChangeJSON(waitingFor: "person")))
        XCTAssertTrue((check(person)?["label"] as? String ?? "").hasPrefix("Timesheet: \(resignLabel) · "))
        XCTAssertEqual(check(person)?["showingSignedFigures"] as? Bool, false)

        let combined = try weeklyReport(change(payChangeJSON(changedBookingIds: ["b02"])))
        XCTAssertFalse((check(combined)?["label"] as? String ?? "").contains("showing last signed figures"))
        XCTAssertEqual(check(combined)?["showingSignedFigures"] as? Bool, false)
    }

    // MARK: Payrun Snapshot timesheet cell

    func testPayrunSnapshotCellReadsAwaitingLineManagerApproval() throws {
        let subject = "p103-subject"
        let lineManager = "p103-lm"
        let roster: [[String: Any]] = [
            ["id": subject, "firstName": "S", "surname": "P", "email": "s103@x.com", "isActive": true, "passwordSet": true,
             "employmentType": "self_employed", "assignedManagerUserIds": [lineManager]],
            ["id": lineManager, "firstName": "L", "surname": "M", "email": "l103@x.com", "isActive": true, "passwordSet": true,
             "manager": true, "role": "manager"],
        ]
        let signed = "2026-11-16T10:00:00Z"
        let parsed = try XCTUnwrap(CanonicalBusinessEngine.callJSON("parsePayrunSnapshotSheet", arguments: [
            "timesheet_\(subject)_2026-11-01",
            ["userId": subject, "weekStartKey": "2026-11-01", "weekEndKey": "2026-11-15",
             "operativeSignedAt": signed, "operativeSignedByName": "S P", "operativeSignatureImageBase64": "x",
             "managerSignedAt": signed, "managerSignedByName": "L M", "managerSignatureImageBase64": "y",
             "weeklyReportOverride": ["lines": [] as [Any]]] as [String: Any],
            "Europe/London",
        ]) as? [String: Any])

        func cell(_ change: RulebookSignedTimesheetChange) -> String? {
            var sheet = parsed
            sheet["bookingsChange"] = change.reportArgument
            let input: [String: Any] = [
                "roster": roster, "organization": [:] as [String: Any],
                "period": ["start": "2026-11-01", "end": "2026-11-15"], "sheets": [sheet],
                "overtimeRequests": [] as [Any], "overtimeReports": [] as [Any], "payeClaimReports": [] as [Any],
                "priceWork": [] as [Any], "expenses": [] as [Any], "timeZone": "Europe/London",
            ]
            let rows = CanonicalBusinessEngine.callJSON("payrunSnapshotRows", arguments: [input]) as? [[String: Any]]
            let row = rows?.first { ($0["personId"] as? String) == subject }
            return ((row?["cells"] as? [String: Any])?["timesheet"] as? [String: Any])?["label"] as? String
        }

        let snapshotLabel = try XCTUnwrap(CanonicalBusinessEngine.constant("TIMESHEET_SNAPSHOT_AWAITING_APPROVAL_LABEL", as: String.self))
        XCTAssertEqual(cell(try change(payChangeJSON())), snapshotLabel)
        XCTAssertEqual(cell(try change(payChangeJSON(waitingFor: "person"))),
                       CanonicalBusinessEngine.constant("TIMESHEET_REPORT_AWAITING_RESIGN_LABEL", as: String.self))
        XCTAssertFalse((cell(try change(payChangeJSON(changedBookingIds: ["b01"]))) ?? "").contains(snapshotLabel))
    }
}
