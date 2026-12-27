import XCTest
@testable import Project_Planner

/// RULEBOOK 1.33.0 iOS follow-on (web hand-off v1.33.0, items 1–3 and 9): PAYE overtime Send → Return
/// (`overtimeChoiceAfter`, `overtimeChoiceView`, `overtimeLineChoice`, `overtimeChoiceDecision`, `overtimeSubmitReady`,
/// `overtimeSubmitLines`, `overtimeReturnReady`, `overtimeReturnWrites`, `overtimeGenerateReady`,
/// `overtimeReportCheck`, `overtimeRequestsSuperseded`, `overtimeDirectWrites` delete), the notices
/// (`overtimeRequestSubmittedMessage`, `overtimeReturnedMessage`, `overtimeDeciderIsLineManager`,
/// `overtimeReturnedRecipients`, `overtimeLineReopened`, `overtimeReopenedRecipients`, `overtimeReopenedMessage`,
/// `overtimeNotificationRange`), the report fields (`overtimeReportRows`, `reportGeneratedText`) and the Payrun Snapshot
/// (`payrunSnapshotPeriods`, `payrunSnapshotCustomPeriod`, `parsePayrunSnapshotSheet`, `payrunSnapshotRows`). Every answer
/// comes from the packed script through `CanonicalBusinessEngine`; these tests lock the Swift inputs and readings. The
/// expected values are the ones web `lib/canonical/canonical.test.ts` asserts for the same inputs.
@MainActor
final class Rulebook1330OvertimeTests: XCTestCase {
    private let org: [String: Any] = [
        "countryCode": "GB",
        "payrollTimePolicy": [
            "standardDayStart": "07:30",
            "standardDayEnd": "16:00",
            "unpaidBreakMinutes": 30,
            "breakWindowStart": "12:00",
            "breakWindowEnd": "12:30",
            "weekdayOutsideStandardMultiplier": 1.5,
            "saturday": [
                "allHoursAtMultiplierMode": false, "definedWindowStart": "07:30", "definedWindowEnd": "14:00",
                "countsAsStandardHours": 8, "outsideWindowMultiplier": 1.5,
            ] as [String: Any],
            "sunday": ["allHoursAtMultiplierMode": true, "allHoursMultiplier": 2, "sameAsSaturday": false] as [String: Any],
        ] as [String: Any],
        "invoicing": ["payePaydayHistory": [["day": 25, "effectiveFrom": "2026-01-01"]]] as [String: Any],
    ]
    private let range = (start: "2026-11-01", end: "2026-11-30")

    override func setUp() {
        super.setUp()
        OrganizationRulebookContext.update(from: Organization(firestoreDocumentId: "TEST-ORG-1330", name: "TEST-Company 1330"))
    }

    override func tearDown() {
        OrganizationRulebookContext.update(from: nil)
        super.tearDown()
    }

    private func booking(_ id: String, _ dayKey: String, _ start: String, _ end: String, person: String = "TEST-sam") -> OvertimeBookingInput {
        OvertimeBookingInput(
            id: id, collection: "bookings", personId: person, dayKey: dayKey, timeSlot: "CUSTOM_HOURS",
            workStartTime: start, workEndTime: end, isBreakRemoved: false, otMultiplierOverride: nil, status: "Confirmed",
            jobId: "TEST-job-1", jobNumber: "J-1", jobName: "TEST Site"
        )
    }

    private var roster: [[String: Any]] {
        [
            ["id": "TEST-sam", "email": "sam@x.test", "isActive": true, "role": ["isOperativeMode": true],
             "assignedManagerUserIds": ["TEST-lm"], "employmentType": "paye"],
            ["id": "TEST-lm", "email": "lm@x.test", "isActive": true, "role": ["isManager": true]],
            ["id": "TEST-adm", "email": "adm@x.test", "isActive": true, "role": ["isAdmin": true]],
        ]
    }

    // MARK: Packed script

    func testThePackedScriptIs1330AndExportsTheSendReturnRules() throws {
        let version = try XCTUnwrap(CanonicalBusinessEngine.rulebookStamp()?.version)
        XCTAssertNotEqual(version.compare("1.33.0", options: .numeric), .orderedAscending, "rulebook \(version) is older than 1.33.0")
        let exports = Set(CanonicalBusinessEngine.exportNames())
        for name in [
            "overtimeChoiceAfter", "overtimeChoiceView", "overtimeLineChoice", "overtimeChoiceDecision", "overtimeSubmitReady",
            "overtimeSubmitLines", "overtimeReturnReady", "overtimeReturnWrites", "overtimeGenerateReady", "overtimeReportCheck",
            "overtimeRequestsSuperseded", "overtimeReturnedMessage", "overtimeReturnedRecipients", "overtimeDeciderIsLineManager",
            "overtimeRequestSubmittedMessage", "overtimeLineReopened", "overtimeReopenedRecipients", "overtimeReopenedMessage",
            "overtimeNotificationRange", "reportGeneratedText", "payrunSnapshotPeriods", "payrunSnapshotCustomPeriod",
            "parsePayrunSnapshotSheet", "payrunSnapshotRows", "OVERTIME_DELETE_WARNING", "OVERTIME_RETURN_LABEL",
        ] {
            XCTAssertTrue(exports.contains(name), "\(name) is not exported")
        }
        XCTAssertEqual(CanonicalBusinessEngine.overtimeText("OVERTIME_RETURN_LABEL", fallback: ""), "Return overtime")
        XCTAssertEqual(CanonicalBusinessEngine.overtimeText("OVERTIME_SEND_FOR_APPROVAL_LABEL", fallback: ""), "Send for approval")
        XCTAssertEqual(CanonicalBusinessEngine.overtimeText("OVERTIME_REPORT_OUT_OF_DATE_LABEL", fallback: ""), "Out of date")
        XCTAssertEqual(CanonicalBusinessEngine.overtimeDeleteWarning?.footnote, "This cannot be undone. A manager can book it again.")
        XCTAssertEqual(CanonicalBusinessEngine.bookingTombstoneCollection, "deletedBookings")
    }

    // MARK: ✓ ✕ ⚙

    /// 1.167.0 (owner, 24 Dec): the ⚙ goes in quarter hours. An older booking's or request's own time off the quarter stays
    /// while it is left alone.
    func testTheCogGoesInQuarterHoursAndKeepsAnOlderTimeLeftAlone() throws {
        let old = booking("TEST-B1", "2026-11-04", "07:10", "18:50")
        func after(_ start: String, _ end: String, request: OvertimeRequestLine? = nil, of booking: OvertimeBookingInput) -> OvertimeChoice.Edit? {
            CanonicalBusinessEngine.overtimeChoiceAfter(
                nil, event: .cog(booking: booking, requestLine: request, start: start, end: end, multiplier: 2)
            )?.edit
        }
        XCTAssertEqual(after("07:10", "18:50", of: old), OvertimeChoice.Edit(start: "07:10", end: "18:50", multiplier: 2), "only the rate changed")
        XCTAssertEqual(after("07:10", "19:00", of: old), OvertimeChoice.Edit(start: "07:10", end: "19:00", multiplier: 2))
        XCTAssertNil(after("07:40", "18:50", of: old), "07:40 is not a quarter hour")
        XCTAssertNotNil(after("07:45", "18:50", of: old))
        XCTAssertNotNil(CanonicalBusinessEngine.overtimeCogPreview(old, organization: org, start: "07:40", end: "18:50", multiplier: nil)?.error)
        XCTAssertNil(CanonicalBusinessEngine.overtimeCogPreview(old, organization: org, start: "07:10", end: "18:50", multiplier: 2)?.error)

        // Deciding a request opens at what the person asked for, which may be off the quarter too.
        let booked = booking("TEST-B1", "2026-11-04", "07:30", "17:00")
        let line = OvertimeRequestLine(
            bookingId: "TEST-B1", collection: "bookings", dayKey: "2026-11-04", jobId: nil, fingerprint: "", action: "edit",
            proposedStart: "07:10", proposedEnd: "18:50", proposedMultiplier: 1.5, cancel: false, overtimeHoursBefore: 0, overtimeHoursAfter: 0
        )
        XCTAssertEqual(CanonicalBusinessEngine.overtimeCogStart(booked, requestLine: line), OvertimeChoice.Edit(start: "07:10", end: "18:50", multiplier: 1.5))
        XCTAssertEqual(CanonicalBusinessEngine.overtimeCogStart(booked, requestLine: nil), OvertimeChoice.Edit(start: "07:30", end: "17:00", multiplier: nil))
        XCTAssertNotNil(after("07:10", "18:50", request: line, of: booked))
        XCTAssertNil(after("07:10", "18:50", of: booked), "nobody asked for 07:10")
    }

    func testTheChoiceStateMachineAndWhatItDraws() throws {
        let tick = try XCTUnwrap(CanonicalBusinessEngine.overtimeChoiceAfter(nil, event: .tick))
        XCTAssertEqual(tick, OvertimeChoice(mark: "tick", edit: nil))
        XCTAssertEqual(CanonicalBusinessEngine.overtimeChoiceAfter(tick, event: .tick), OvertimeChoice.empty, "a second ✓ clears it")
        let cross = try XCTUnwrap(CanonicalBusinessEngine.overtimeChoiceAfter(tick, event: .cross))
        XCTAssertEqual(cross.mark, "cross")
        let b1 = booking("TEST-B1", "2026-11-04", "06:30", "14:00")
        let cog = try XCTUnwrap(CanonicalBusinessEngine.overtimeChoiceAfter(tick, event: .cog(booking: b1, requestLine: nil, start: "7:30", end: "17:00", multiplier: 2)))
        XCTAssertEqual(cog, OvertimeChoice(mark: "none", edit: OvertimeChoice.Edit(start: "07:30", end: "17:00", multiplier: 2)), "the cog unticks")
        let cogTick = try XCTUnwrap(CanonicalBusinessEngine.overtimeChoiceAfter(cog, event: .tick))
        XCTAssertEqual(CanonicalBusinessEngine.overtimeChoiceDecision(cogTick), .edit(start: "07:30", end: "17:00", multiplier: 2))
        XCTAssertNil(CanonicalBusinessEngine.overtimeChoiceDecision(cog), "⚙ still needs ✓ or ✕")
        XCTAssertEqual(CanonicalBusinessEngine.overtimeChoiceDecision(cross), .strike)
        XCTAssertEqual(CanonicalBusinessEngine.overtimeChoiceDecision(tick), .approve)
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeChoiceAfter(tick, event: .cog(booking: b1, requestLine: nil, start: "07:30", end: "07:30", multiplier: nil)), tick,
            "an invalid cog changes nothing"
        )

        let look = CanonicalBusinessEngine.overtimeChoiceView(tick, booking: b1, organization: org, role: "person")
        XCTAssertEqual(look, OvertimeChoiceLook(
            tick: "filled", cross: "grey", cog: "grey", figureStruck: false, oldFigure: "1h × 1.5 = 1.5h", newFigure: nil,
            label: "Confirmed", complete: true
        ))
        let idle = CanonicalBusinessEngine.overtimeChoiceView(nil, booking: b1, organization: org, role: "person")
        XCTAssertEqual([idle.tick, idle.cross, idle.cog], ["idle", "idle", "idle"])
        XCTAssertEqual(CanonicalBusinessEngine.overtimeChoiceView(cross, booking: b1, organization: org, role: "decider").label, "Declined")
        let sunday = booking("TEST-B4", "2026-11-08", "07:30", "14:00")
        let removed = CanonicalBusinessEngine.overtimeChoiceView(cross, booking: sunday, organization: org, role: "person")
        XCTAssertEqual([removed.newFigure, removed.label], ["Booking removed", "Not worked"])
        XCTAssertTrue(removed.figureStruck)
        XCTAssertEqual(CanonicalBusinessEngine.overtimeChoiceLabels(role: "person")["tick"], "Confirmed")
        XCTAssertEqual(CanonicalBusinessEngine.overtimeChoiceLabels(role: "decider")["tick"], "Approved")
    }

    // MARK: Send for approval → Return → Generate

    func testSendReturnAndGenerateFollowTheButtonRules() throws {
        let b1 = booking("TEST-B1", "2026-11-04", "06:30", "14:00")
        let b2 = booking("TEST-B2", "2026-11-05", "07:30", "18:00")
        let lines = CanonicalBusinessEngine.payeOvertimeLines(
            personIds: ["TEST-sam"], bookings: [b1, b2], organization: org, range: range, reviews: [], requests: []
        )
        XCTAssertEqual(lines.map(\.state), ["needsReview", "needsReview"])
        let unmarked = CanonicalBusinessEngine.overtimeSubmitReady(lines: lines, choices: [:])
        XCTAssertFalse(unmarked.ready)
        XCTAssertEqual(unmarked.undecidedCount, 2)
        XCTAssertEqual(unmarked.message, CanonicalBusinessEngine.overtimeText("OVERTIME_SUBMIT_UNDECIDED_MESSAGE", fallback: ""))

        let choices: [String: OvertimeChoice] = ["TEST-B1": OvertimeChoice(mark: "tick", edit: nil), "TEST-B2": OvertimeChoice(mark: "cross", edit: nil)]
        let ready = CanonicalBusinessEngine.overtimeSubmitReady(lines: lines, choices: choices)
        XCTAssertTrue(ready.ready)
        XCTAssertEqual(ready.bookingIds, ["TEST-B1", "TEST-B2"])
        let built = CanonicalBusinessEngine.overtimeSubmitLines(
            lines: lines, choices: choices, bookings: [b1, b2], organization: org, personIds: ["TEST-sam"]
        )
        XCTAssertEqual(built.refused, [])
        XCTAssertEqual(built.lines.map { $0["action"] as? String }, ["keep", "strike"])
        XCTAssertEqual(built.lines.last?["proposedEnd"] as? String, "16:00", "✕ on a weekday trims to the working day")
        XCTAssertEqual(CanonicalBusinessEngine.overtimeLineChoice(lines[0], choices: choices), choices["TEST-B1"])

        var stored = try XCTUnwrap(CanonicalBusinessEngine.overtimeRequestWriteFields(
            userId: "TEST-sam", rangeStart: range.start, rangeEnd: range.end, lines: built.lines, personIds: ["TEST-sam"], bookings: [b1, b2]
        ))
        stored["createdAt"] = 1
        let request = try XCTUnwrap(CanonicalBusinessEngine.parseOvertimeRequestDocument(docId: "TEST-R1", data: stored))
        XCTAssertEqual(CanonicalBusinessEngine.overtimeRequestsSuperseded([request], userId: "TEST-SAM", bookingIds: ["TEST-B1", "TEST-B2"]), ["TEST-R1"])
        XCTAssertEqual(CanonicalBusinessEngine.overtimeRequestsSuperseded([request], userId: "TEST-sam", bookingIds: ["TEST-B1"]), [])
        let waiting = CanonicalBusinessEngine.payeOvertimeLines(
            personIds: ["TEST-sam"], bookings: [b1, b2], organization: org, range: range, reviews: [], requests: [request]
        )
        XCTAssertEqual(waiting.map(\.state), ["waiting", "waiting"])
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeSubmitReady(lines: waiting, choices: [:]).message,
            CanonicalBusinessEngine.overtimeText("OVERTIME_SUBMIT_NOTHING_CHANGED_MESSAGE", fallback: ""),
            "waiting lines are locked"
        )

        // The line manager ✓ B1 and ✕ B2 ("I don't agree"): Return writes reviews, no booking change.
        let plan = try XCTUnwrap(CanonicalBusinessEngine.overtimeReturnWrites(
            request: request, decisions: ["TEST-B1": .approve, "TEST-B2": .strike], bookings: ["TEST-B1": b1, "TEST-B2": b2],
            organization: org, deciderId: "TEST-lm", requesterIds: ["TEST-sam"], unreadableBookingIds: []
        ))
        XCTAssertTrue(plan.ok)
        XCTAssertTrue(plan.bookingWrites.isEmpty && plan.bookingDeletes.isEmpty)
        XCTAssertEqual(plan.message, "Returned 2 lines.")
        let reviews = try plan.reviewWrites.map { write -> OvertimeReviewRecord in
            var fields = write.fields
            fields["reviewedAt"] = 10
            return try XCTUnwrap(CanonicalBusinessEngine.parseOvertimeReviewDocument(docId: write.docId, data: fields))
        }
        var returnedData = stored
        for (key, value) in plan.requestFields { returnedData[key] = value }
        returnedData["decidedAt"] = 10
        let returned = try XCTUnwrap(CanonicalBusinessEngine.parseOvertimeRequestDocument(docId: "TEST-R1", data: returnedData))
        let after = CanonicalBusinessEngine.payeOvertimeLines(
            personIds: ["TEST-sam"], bookings: [b1, b2], organization: org, range: range, reviews: reviews, requests: [returned],
            names: ["TEST-lm": "TEST Lee"]
        )
        XCTAssertEqual(after.map(\.state), ["returnedApproved", "returnedDeclined"])
        XCTAssertEqual(after.last?.deciderName, "TEST Lee")
        XCTAssertNotNil(after.first?.sentLine)
        // After a Return, Send stays grey until a line changes; only the changed line is sent.
        XCTAssertFalse(CanonicalBusinessEngine.overtimeSubmitReady(lines: after, choices: [:]).ready)
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeSubmitReady(lines: after, choices: ["TEST-B2": OvertimeChoice(mark: "tick", edit: nil)]).bookingIds,
            ["TEST-B2"]
        )
        // Generate: every line returned, nothing unsent.
        XCTAssertTrue(CanonicalBusinessEngine.overtimeGenerateReady(lines: after, hasLineManager: true, choices: [:], reports: []).ready)
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeGenerateReady(
                lines: after, hasLineManager: true, choices: ["TEST-B2": OvertimeChoice(mark: "tick", edit: nil)], reports: []
            ).message,
            CanonicalBusinessEngine.overtimeText("OVERTIME_GENERATE_UNSENT_MESSAGE", fallback: "")
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeGenerateReady(lines: lines, hasLineManager: true, choices: [:], reports: []).message,
            CanonicalBusinessEngine.overtimeText("OVERTIME_GENERATE_NOT_READY_MESSAGE", fallback: "")
        )

        // RULEBOOK 1.198.0: grey with the reason while nobody can say whether the range has its report already.
        func reads(_ state: OvertimeReportsState?) -> OvertimeButtonReadiness {
            CanonicalBusinessEngine.overtimeGenerateReady(lines: after, hasLineManager: true, choices: [:], reports: [], reportsState: state)
        }
        XCTAssertTrue(reads(.read).ready)
        XCTAssertTrue(reads(nil).ready)
        XCTAssertFalse(reads(.reading).ready)
        XCTAssertNil(reads(.reading).retry)
        XCTAssertFalse(reads(.failed).ready)
        XCTAssertEqual(reads(.failed).retry, true)
        XCTAssertEqual(reads(.failed).message, CanonicalBusinessEngine.overtimeText("OVERTIME_GENERATE_UNREAD_MESSAGE", fallback: ""))
        // The phone's own copy, which comes without an error when there is no signal, is not read.
        XCTAssertEqual(OvertimeReportsState(fromCache: true), .failed)
        XCTAssertEqual(OvertimeReportsState(fromCache: false), .read)

        // The report: the declined line at 0h "Declined by TEST Lee"; Generate grey while it is up to date.
        var snapshot = try XCTUnwrap(CanonicalBusinessEngine.overtimeReportSnapshot(
            userId: "TEST-sam", userName: "TEST Sam", companyName: "TEST-Co", rangeStart: range.start, rangeEnd: range.end,
            lines: after, generatedBy: "TEST-sam"
        ))
        snapshot["generatedAt"] = 1_762_437_900_000.0
        let report = try XCTUnwrap(CanonicalBusinessEngine.parseOvertimeReportDocument(docId: "TEST-REP", data: snapshot))
        func matches(_ bookings: [OvertimeBookingInput]) -> OvertimeReportCheck {
            CanonicalBusinessEngine.overtimeReportCheck(
                report, reads: OvertimeReportReads(
                    workingHours: .read, people: .read, bookings: .read, managerSiteBookings: .read, requests: .read, reviews: .read
                ), personIds: ["TEST-sam"], bookings: bookings, reviews: reviews, requests: [returned], organization: org
            )
        }
        XCTAssertEqual(matches([b1, b2]), .upToDate)
        XCTAssertFalse(CanonicalBusinessEngine.overtimeGenerateReady(lines: after, hasLineManager: true, choices: [:], reports: [report]).ready)
        let rows = try XCTUnwrap(CanonicalBusinessEngine.overtimeReportRows(report.raw))
        XCTAssertEqual(rows.documentTitle, "Overtime report")
        XCTAssertEqual(rows.columns, ["Day", "Job", "Start–Finish", "Overtime"])
        XCTAssertEqual(rows.table.map(\.overtime), ["1h × 1.5 = 1.5h", "0h"])
        XCTAssertEqual(rows.table.last?.note, "Declined by TEST Lee")
        XCTAssertEqual(rows.table.last?.declined, true)
        // RULEBOOK 1.121.0 §1: fixed English words (`englishInstantStampText`), so JavaScriptCore writes what web
        // writes (before 1.121.0 it wrote "6 Nov 2025 at 14:05"; owner accepted the change, 8 Dec 2026).
        XCTAssertEqual(rows.generated, "6 Nov 2025, 14:05 by TEST Sam")
        XCTAssertEqual(rows.footer, "TEST-Co · Overtime report · TEST Sam")
        XCTAssertFalse(rows.outOfDate)
        // A manager changes B1: the line reopens and the saved report is out of date.
        var moved = b1
        moved.workEndTime = "15:00"
        XCTAssertEqual(matches([moved, b2]), .outOfDate)
    }

    /// The server takes every new report, so a second one for the range is kept out by looking: the saved reports are read
    /// again when the app comes back to the front, and once more before a report is saved, from the lines of that moment.
    func testTheSavedReportsAreReadAgainBeforeAReportIsSaved() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let screen = try String(
            contentsOf: root.appendingPathComponent("Project Planner/Views/Overtime/OvertimeViews.swift"), encoding: .utf8
        )
        XCTAssertTrue(screen.contains(".reloadsOnForeground { await loadReports() }"))
        let make = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "private func generateReport() async {", in: screen))
        let steps = [
            "await loadReports()", "let lines = currentLines(", "guard generateReadiness(lines).ready else {",
            "firebaseBackend.saveOvertimeReport(",
        ].map { make.range(of: $0)?.lowerBound }
        XCTAssertFalse(steps.contains(nil), "every step is there")
        XCTAssertEqual(steps.compactMap { $0 }, steps.compactMap { $0 }.sorted(), "and in this order")
    }

    func testAnApprovedRedXDeletesTheBookingWithItsTombstone() throws {
        let sunday = booking("TEST-B4", "2026-11-08", "07:30", "14:00")
        XCTAssertEqual(CanonicalBusinessEngine.overtimeStrikeOutcome(sunday, organization: org)?.kind, "delete")
        let line = try XCTUnwrap(CanonicalBusinessEngine.overtimeRequestLineFields(sunday, organization: org, proposal: .strike, personIds: ["TEST-sam"]))
        let request = try XCTUnwrap(CanonicalBusinessEngine.parseOvertimeRequestDocument(docId: "TEST-R4", data: [
            "userId": "TEST-sam", "rangeStart": range.start, "rangeEnd": range.end, "status": "pending", "lines": [line.raw],
        ]))
        let plan = try XCTUnwrap(CanonicalBusinessEngine.overtimeReturnWrites(
            request: request, decisions: ["TEST-B4": .approve], bookings: ["TEST-B4": sunday], organization: org,
            deciderId: "TEST-lm", requesterIds: ["TEST-sam"], unreadableBookingIds: []
        ))
        let delete = try XCTUnwrap(plan.bookingDeletes.first)
        XCTAssertEqual(delete.collection, "bookings")
        XCTAssertEqual(delete.bookingId, "TEST-B4")
        XCTAssertEqual(delete.tombstone["overtimeRequestId"] as? String, "TEST-R4")
        XCTAssertEqual(delete.tombstone["deletedBy"] as? String, "TEST-lm")
        XCTAssertEqual(delete.tombstone["deletedFrom"] as? String, "ios")
        XCTAssertEqual(plan.reviewWrites.first?.fields["decision"] as? String, "deleted")
        XCTAssertEqual(plan.requestFields["deletedBookingIds"] as? [String], ["TEST-B4"])

        // No line manager: the direct red X deletes it too, with a tombstone that names no request.
        let direct = try XCTUnwrap(CanonicalBusinessEngine.overtimeDirectWrites(
            sunday, action: .strike, userId: "TEST-sam", reviewerId: "TEST-sam", organization: org
        ))
        XCTAssertNil(direct.bookingWrite)
        XCTAssertEqual(direct.bookingDelete?.bookingId, "TEST-B4")
        XCTAssertNil(direct.bookingDelete?.tombstone["overtimeRequestId"])
        XCTAssertEqual(direct.bookingDelete?.tombstone["deletedFrom"] as? String, "ios")
        XCTAssertEqual(direct.reviewWrite.fields["decision"] as? String, "deleted")
        XCTAssertTrue(direct.hoursChanged)
    }

    /// The person's own ✕ is judged against the booking as it is stored when it is saved: one the office changed, moved or
    /// deleted meanwhile is left as it is (web `applyDirectOvertime`).
    func testAnOwnChangeNeverWritesOverABookingThatChangedMeanwhile() {
        let shown = booking("TEST-B1", "2026-11-04", "07:30", "18:00")
        XCTAssertNil(OvertimeBookingChangedMeanwhile.refusal(shown: shown, stored: shown))
        let changed = booking("TEST-B1", "2026-11-04", "07:30", "20:00")
        XCTAssertNotNil(OvertimeBookingChangedMeanwhile.refusal(shown: shown, stored: changed))
        let moved = booking("TEST-B1", "2026-11-05", "07:30", "18:00")
        XCTAssertNotNil(OvertimeBookingChangedMeanwhile.refusal(shown: shown, stored: moved))
        XCTAssertNotNil(OvertimeBookingChangedMeanwhile.refusal(shown: shown, stored: nil))
    }

    /// The answer to a save is lost and its steps run again: the booking as this press left it is saved, one that somebody
    /// else changed is not (web `applyDirectOvertime`).
    func testAnOwnChangeWhoseAnswerWasLostIsNotSomebodyElsesChange() throws {
        let late = booking("TEST-B1", "2026-11-04", "07:30", "18:00")
        let trimmed = try XCTUnwrap(CanonicalBusinessEngine.overtimeDirectWrites(
            late, action: .strike, userId: "TEST-sam", reviewerId: "TEST-sam", organization: org
        ))
        let end = try XCTUnwrap(trimmed.bookingWrite?.set["workEndTime"] as? String)
        var left = late
        left.workEndTime = end
        XCTAssertNotNil(OvertimeBookingChangedMeanwhile.refusal(shown: late, stored: left))
        XCTAssertTrue(OvertimeBookingChangedMeanwhile.isWritten(by: trimmed, stored: left))
        XCTAssertFalse(OvertimeBookingChangedMeanwhile.isWritten(by: trimmed, stored: booking("TEST-B1", "2026-11-04", "07:30", "20:00")))
        XCTAssertFalse(OvertimeBookingChangedMeanwhile.isWritten(by: trimmed, stored: nil))

        let sunday = booking("TEST-B4", "2026-11-08", "08:00", "12:00")
        let removed = try XCTUnwrap(CanonicalBusinessEngine.overtimeDirectWrites(
            sunday, action: .strike, userId: "TEST-sam", reviewerId: "TEST-sam", organization: org
        ))
        XCTAssertTrue(OvertimeBookingChangedMeanwhile.isWritten(by: removed, stored: nil))
        XCTAssertFalse(OvertimeBookingChangedMeanwhile.isWritten(by: removed, stored: sunday))
    }

    /// The answer to a Return is lost and its steps run again: the request as this press left it is saved, with the answer of
    /// the first run; somebody else's decision, or a request still waiting, is not taken for it (web `returnOvertimeRequest`).
    func testAReturnWhoseAnswerWasLostIsNotSomebodyElsesDecision() throws {
        let b1 = booking("TEST-B1", "2026-11-04", "07:30", "18:00")
        let built = CanonicalBusinessEngine.overtimeSubmitLines(
            lines: CanonicalBusinessEngine.payeOvertimeLines(
                personIds: ["TEST-sam"], bookings: [b1], organization: org, range: range, reviews: [], requests: []
            ),
            choices: ["TEST-B1": OvertimeChoice(mark: "tick", edit: nil)], bookings: [b1], organization: org, personIds: ["TEST-sam"]
        )
        var waiting = try XCTUnwrap(CanonicalBusinessEngine.overtimeRequestWriteFields(
            userId: "TEST-sam", rangeStart: range.start, rangeEnd: range.end, lines: built.lines, personIds: ["TEST-sam"], bookings: [b1]
        ))
        waiting["createdAt"] = 1
        let plan = try XCTUnwrap(CanonicalBusinessEngine.overtimeReturnWrites(
            request: try XCTUnwrap(CanonicalBusinessEngine.parseOvertimeRequestDocument(docId: "TEST-R1", data: waiting)),
            decisions: ["TEST-B1": .approve], bookings: ["TEST-B1": b1],
            organization: org, deciderId: "TEST-lm", requesterIds: ["TEST-sam"], unreadableBookingIds: []
        ))
        XCTAssertTrue(plan.ok)
        let returned = waiting.merging(plan.requestFields) { _, new in new }

        let attempt = OvertimeReturnAttempt()
        XCTAssertNil(attempt.savedAnswer(stored: returned), "nothing was written by this press yet")
        attempt.wrote(plan.requestFields, answer: ["message": plan.message])
        XCTAssertEqual(attempt.savedAnswer(stored: returned)?["message"] as? String, plan.message)
        XCTAssertNil(attempt.savedAnswer(stored: waiting))
        XCTAssertNil(attempt.savedAnswer(stored: returned.merging(["decidedBy": "TEST-other"]) { _, new in new }))
        let otherPhone: [String: Any] = ["decisions": ["TEST-B1": ["action": "strike"]]]
        XCTAssertNil(attempt.savedAnswer(stored: returned.merging(otherPhone) { _, new in new }), "their own other decision, from another phone")
        XCTAssertNil(attempt.savedAnswer(stored: [:]))
    }

    /// RULEBOOK 1.159.0 (P573): the same queued change replayed twice gives the same row, so nobody is told twice.
    func testAReplayedChangeGivesTheSameReopenRow() throws {
        let b1 = booking("TEST-B1", "2026-11-04", "06:30", "14:00")
        let review = try XCTUnwrap(CanonicalBusinessEngine.parseOvertimeReviewDocument(docId: "TEST-sam_TEST-B1", data: [
            "userId": "TEST-sam", "bookingId": "TEST-B1", "decision": "approved",
            "fingerprint": CanonicalBusinessEngine.overtimeBookingFingerprint(b1), "requestId": "TEST-R1",
        ]))
        func rows(_ changeId: String) -> [OvertimeReopenedNotificationRow] {
            CanonicalBusinessEngine.overtimeReopenedNotifications(
                organizationId: "TEST-ORG", before: b1, after: nil, organization: org, roster: roster, operatives: [],
                actorUserId: "TEST-adm", personName: "Sam Test", reviews: [review], requests: [], changeId: changeId
            )
        }
        let first = rows("TEST-ENTRY-1")
        XCTAssertEqual(first.map(\.userId), ["TEST-sam", "TEST-lm"])
        XCTAssertEqual(first.map(\.type), ["overtime_request_reviewed", "overtime_request_submitted"])
        XCTAssertEqual(first.map(\.deepLinkUserId), [nil, "TEST-sam"])
        XCTAssertTrue(first.allSatisfy { UUID(uuidString: $0.id ?? "") != nil })
        XCTAssertEqual(rows("TEST-ENTRY-1"), first)
        XCTAssertNotEqual(rows("TEST-ENTRY-2").map(\.id), first.map(\.id))
    }

    // MARK: Notices and where they open

    func testSendReturnAndReopenNotices() throws {
        let submitted = try XCTUnwrap(CanonicalBusinessEngine.overtimeRequestSubmittedMessage(
            requesterName: "Sam", rangeStart: "2026-10-26", rangeEnd: "2026-11-25"
        ))
        XCTAssertEqual(submitted.title, "Overtime request from Sam")
        XCTAssertEqual(submitted.message, "Sam sent their overtime for Mon 26 Oct – Wed 25 Nov for approval.")
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeReturnedMessage(deciderName: "Lee Manager", deciderIsLineManager: true)?.message,
            "Your line manager Lee Manager has returned your overtime request"
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeReturnedMessage(deciderName: "Ada Admin", deciderIsLineManager: false)?.message,
            "Ada Admin has returned your overtime request"
        )
        XCTAssertTrue(CanonicalBusinessEngine.overtimeDeciderIsLineManager(decider: "TEST-lm", requester: roster[0], roster: roster))
        XCTAssertFalse(CanonicalBusinessEngine.overtimeDeciderIsLineManager(decider: "TEST-adm", requester: roster[0], roster: roster))
        XCTAssertEqual(CanonicalBusinessEngine.overtimeReturnedRecipients(requester: "TEST-sam", decider: "TEST-lm", roster: roster), ["TEST-sam"])

        // Reopen: a returned line tells the person and their line manager, never the editor.
        let b1 = booking("TEST-B1", "2026-11-04", "06:30", "14:00")
        var moved = b1
        moved.workEndTime = "15:00"
        let review = try XCTUnwrap(CanonicalBusinessEngine.parseOvertimeReviewDocument(docId: "TEST-sam_TEST-B1", data: [
            "userId": "TEST-sam", "bookingId": "TEST-B1", "decision": "approved",
            "fingerprint": CanonicalBusinessEngine.overtimeBookingFingerprint(b1), "requestId": "TEST-R1",
        ]))
        let outcome = CanonicalBusinessEngine.overtimeLineReopened(before: b1, after: moved, organization: org, reviews: [review], requests: [])
        XCTAssertTrue(outcome.reopened)
        XCTAssertTrue(outcome.returned)
        XCTAssertFalse(CanonicalBusinessEngine.overtimeLineReopened(before: b1, after: b1, organization: org, reviews: [review], requests: []).reopened)
        let unreadable = CanonicalBusinessEngine.overtimeLineReopened(before: b1, after: nil, organization: org, reviews: nil, requests: nil)
        XCTAssertTrue(unreadable.reopened, "an editor who cannot read the records: any overtime change counts")
        XCTAssertFalse(unreadable.returned)
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeReopenedRecipients(bookedId: "TEST-sam", actor: "TEST-adm", roster: roster, operatives: [], returned: true),
            ["TEST-sam", "TEST-lm"]
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeReopenedRecipients(bookedId: "TEST-sam", actor: "TEST-lm", roster: roster, operatives: [], returned: true),
            ["TEST-sam"]
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeReopenedMessage(dayKey: "2026-11-04", jobNumber: "J-1", forLineManager: false, personName: nil)?.message,
            "Your booking on Wed 4 Nov (J-1) changed. Check that overtime line and send it again."
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeReopenedMessage(dayKey: "2026-11-04", jobNumber: "J-1", forLineManager: true, personName: "Sam Test")?.message,
            "Sam Test's booking on Wed 4 Nov (J-1) changed after you returned their overtime. They need to check it and send it again."
        )

        // Where an overtime notice opens: the current payrun, a past one, or the request's own range.
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeNotificationRange(organization: org, todayKey: "2026-11-06", rangeStart: "2026-10-26", rangeEnd: "2026-11-25", dayKey: nil),
            OvertimeNotificationRange(range: "current", start: "2026-10-26", end: "2026-11-25")
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.overtimeNotificationRange(organization: org, todayKey: "2026-11-06", rangeStart: nil, rangeEnd: nil, dayKey: "2026-10-04"),
            OvertimeNotificationRange(range: "past", start: "2026-09-26", end: "2026-10-25")
        )
        XCTAssertNil(CanonicalBusinessEngine.overtimeNotificationRange(organization: org, todayKey: "2026-11-06", rangeStart: nil, rangeEnd: nil, dayKey: nil))
    }

    func testReportGeneratedTextIsTheRulebooks() {
        let text = CanonicalBusinessEngine.reportGeneratedText(
            generatedAtMs: 1_762_437_900_000, generatedBy: "TEST-sam", userId: "TEST-sam", userName: "Sam Test", now: nil
        )
        XCTAssertTrue(text.generatedAt.hasPrefix("6 Nov 2025") && text.generatedAt.hasSuffix("14:05"), text.generatedAt)
        XCTAssertEqual(text.generated, "\(text.generatedAt) by Sam Test")
        XCTAssertEqual(
            CanonicalBusinessEngine.reportGeneratedText(
                generatedAtMs: 1_762_437_900_000, generatedBy: "TEST-adm", userId: "TEST-sam", userName: "Sam Test",
                generatedByName: "TEST Ada", now: nil
            ).generatedBy,
            "TEST Ada"
        )
    }

    // MARK: Payrun Snapshot

    func testPayrunSnapshotPeriodsRowsAndLinks() throws {
        let periods = CanonicalBusinessEngine.payrunSnapshotPeriods(organization: org, todayKey: "2026-11-06")
        XCTAssertEqual(periods.paye, PayrunSnapshotPeriod(kind: "paye", start: "2026-10-26", end: "2026-11-25", label: "PAYE payrun: 26 Oct – 25 Nov · paid 25 Nov"))
        XCTAssertEqual(
            CanonicalBusinessEngine.payrunSnapshotCustomPeriod(start: "2026-11-10", end: "2026-11-01"),
            PayrunSnapshotPeriod(kind: "custom", start: "2026-11-01", end: "2026-11-10", label: "Custom: Sun 1 Nov – Tue 10 Nov")
        )
        XCTAssertNil(CanonicalBusinessEngine.payrunSnapshotCustomPeriod(start: "", end: "2026-11-01"))
        let sheet = try XCTUnwrap(CanonicalBusinessEngine.parsePayrunSnapshotSheet(
            docId: "timesheet_TEST-sam_1", data: ["userId": "TEST-sam", "weekStartKey": "2026-11-02", "weekEndKey": "2026-11-08"]
        ))
        XCTAssertEqual(sheet["startDayKey"] as? String, "2026-11-02")
        XCTAssertNil(CanonicalBusinessEngine.parsePayrunSnapshotSheet(docId: "invoicing", data: ["userId": "TEST-sam"]))

        let people: [[String: Any]] = [
            ["id": "TEST-sam", "email": "sam@x.test", "firstName": "Sam", "surname": "Test", "isActive": true, "passwordSet": true,
             "role": ["isOperativeMode": true], "operativeMode": true, "assignedManagerUserIds": ["TEST-lm"], "employmentType": "paye"],
            ["id": "TEST-lm", "email": "lm@x.test", "firstName": "Lee", "surname": "Manager", "isActive": true, "passwordSet": true,
             "role": ["isManager": true], "manager": true, "employmentType": "self_employed"],
        ]
        let pending = try XCTUnwrap(CanonicalBusinessEngine.parseOvertimeRequestDocument(docId: "TEST-R1", data: [
            "userId": "TEST-sam", "rangeStart": "2026-10-26", "rangeEnd": "2026-11-25", "status": "pending", "lines": [[String: Any]](),
        ]))
        let fuel = try XCTUnwrap(CanonicalBusinessEngine.parsePayeClaimDocument(
            kind: .expense, docId: "TEST-E1", data: ["userId": "TEST-sam", "title": "TEST-Fuel", "date": "2026-11-02", "amount": 5],
            organizationId: "TEST-ORG-1330"
        ))
        let rows = CanonicalBusinessEngine.payrunSnapshotRows(
            roster: people,
            organization: org,
            period: try XCTUnwrap(periods.paye),
            inputs: PayrunSnapshotInputs(overtimeRequests: [pending], expenses: [fuel]),
            bookings: [],
            operatives: [],
            // RULEBOOK 1.116.0: the line manager looks; Sam is theirs, their own row opens their own page.
            viewer: people[1],
            timesheetSubjectIds: []
        )
        XCTAssertEqual(rows.map(\.name), ["Lee Manager", "Sam Test"])
        let sam = try XCTUnwrap(rows.last)
        XCTAssertEqual(sam.levelLabel, "Operative")
        XCTAssertEqual(sam.employmentLabel, "PAYE")
        XCTAssertEqual(sam.cells.timesheet.tone, "blocked")
        XCTAssertNil(sam.cells.timesheet.link, "red cells open nothing")
        XCTAssertEqual(sam.cells.overtime.label, "Submitted")
        XCTAssertEqual(sam.cells.overtime.link, PayrunSnapshotLink(kind: "overtime", scope: "users", personId: "TEST-sam", start: "2026-10-26", end: "2026-11-25"))
        XCTAssertEqual(sam.cells.expenses.label, "1 item, no report")
        XCTAssertEqual(sam.cells.expenses.link?.kind, "expenses")
        XCTAssertEqual(sam.cells.priceWork.label, "No items")
        let lee = try XCTUnwrap(rows.first)
        XCTAssertEqual(lee.employmentLabel, "Self-employed")
        XCTAssertEqual(lee.cells.overtime.label, "Self Employed")
        XCTAssertEqual(lee.cells.timesheet.link?.kind, "timesheet")
        XCTAssertEqual(lee.cells.timesheet.link?.scope, "mine")
        XCTAssertEqual(
            CanonicalBusinessEngine.payrunSnapshotColumns,
            ["Name", "User level", "Employment type", "Timesheet", "Overtime", "Expenses", "Price work"]
        )
    }
}
