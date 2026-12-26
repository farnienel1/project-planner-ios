//
//  Rulebook1102Tests.swift
//  RULEBOOK 1.102.0 (owner decisions 2 Dec; web `canonical.test.ts` "1.102.0"): pending people are never offered on a
//  booking picker (`isBookablePerson` / `personSignUpPending`), a kept pending placeholder never hides the live account
//  (web `preferBookableAccount`), Export compares pay itself, the pay rows of the change card and the next step, and
//  ⚙ writes the break toggle only when it changed. Every answer comes from the packed script.
//

import XCTest
@testable import Project_Planner

@MainActor
final class Rulebook1102Tests: XCTestCase {
    private let org = "org-1102"

    private func account(
        _ id: String,
        email: String,
        passwordSet: Bool = true,
        isActive: Bool = true,
        role: UserRole = .operative,
        permissions: UserPermissions = UserPermissions(operativeMode: true)
    ) -> AppUser {
        AppUser(
            id: id,
            email: email,
            organizationId: org,
            role: role,
            firstName: "TEST-\(id)",
            surname: "Person",
            isActive: isActive,
            passwordSet: passwordSet,
            permissions: permissions
        )
    }

    private func row(email: String, id: UUID = UUID()) -> Operative {
        Operative(id: id, firstName: "TEST-Row", lastName: "Person", email: email, startDate: Date(timeIntervalSince1970: 0))
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: (a) The rule, through the script

    func testRulebookIsAtLeast1102() {
        XCTAssertTrue(CanonicalBusinessEngine.exportNames().contains("isBookablePerson"))
        XCTAssertTrue(CanonicalBusinessEngine.exportNames().contains("personSignUpPending"))
        XCTAssertNotNil(CanonicalBusinessEngine.constant("TIMESHEET_CHANGE_PAY_CHANGED_BACK_PERSON", as: String.self))
    }

    func testWhoIsBookable() {
        XCTAssertTrue(BookablePeople.isBookable(account("live", email: "a@x.test")))
        XCTAssertFalse(BookablePeople.isBookable(account("pending", email: "a@x.test", passwordSet: false)))
        var pendingStatus = account("status", email: "a@x.test")
        pendingStatus.status = "Pending"
        XCTAssertFalse(BookablePeople.isBookable(pendingStatus), "status pending in any letter case")
        XCTAssertTrue(BookablePeople.signUpPending(pendingStatus))
        XCTAssertFalse(BookablePeople.isBookable(account("off", email: "a@x.test", isActive: false)))
        XCTAssertFalse(BookablePeople.signUpPending(account("off", email: "a@x.test", isActive: false)), "deactivated is not pending")
        var ghost = account("ghost", email: "", passwordSet: false)
        ghost.isGhost = true
        XCTAssertTrue(BookablePeople.isBookable(ghost), "a ghost has no login by design and is bookable")
        var deleted = account("del", email: "")
        deleted.firstName = "Deleted"
        deleted.surname = "user"
        XCTAssertFalse(BookablePeople.isBookable(deleted))
    }

    func testAKeptPendingPlaceholderGivesWayToTheLiveAccount() {
        let placeholder = account("placeholder", email: "Jo@x.test", passwordSet: false)
        let live = account("live", email: "jo@x.test")
        XCTAssertEqual(BookablePeople.preferBookableAccount([placeholder, live], placeholder)?.id, "live")
        XCTAssertEqual(BookablePeople.preferBookableAccount([placeholder, live], live)?.id, "live")
        // Through `formerUserIds` when the emails differ.
        var renamed = account("renamed", email: "new@x.test")
        renamed.formerUserIds = ["PLACEHOLDER"]
        XCTAssertEqual(BookablePeople.preferBookableAccount([placeholder, renamed], placeholder)?.id, "renamed")
        // A deactivated account is never swapped.
        let off = account("off", email: "jo@x.test", isActive: false)
        XCTAssertEqual(BookablePeople.preferBookableAccount([off, live], off)?.id, "off")
        // No live account: the placeholder stays (the caller skips it).
        XCTAssertEqual(BookablePeople.preferBookableAccount([placeholder], placeholder)?.id, "placeholder")
    }

    // MARK: (a) Select Operatives / the Scheduling wizard

    func testSchedulingLeavesOutPendingPeopleAndRowsOnTheirEmail() {
        let pending = account("pending-uid", email: "new@x.test", passwordSet: false)
        let pendingRow = row(email: "NEW@x.test")
        let live = account("live-uid", email: "live@x.test")
        let rows = ScheduleBookablePersonBuilder.operativesForScheduling(operatives: [pendingRow], users: [pending, live])
        XCTAssertFalse(rows.contains { $0.id == pendingRow.id }, "a row on a pending invite's email is not offered")
        XCTAssertFalse(rows.contains { Booking.operativeMatchKey(for: $0.id) == "pending-uid" })
        XCTAssertTrue(rows.contains { Booking.operativeMatchKey(for: $0.id) == "live-uid" })

        // A signed-up users document on the same email keeps the row bookable.
        let sameEmailLive = account("other-uid", email: "new@x.test")
        let kept = ScheduleBookablePersonBuilder.operativesForScheduling(operatives: [pendingRow], users: [pending, sameEmailLive])
        XCTAssertTrue(kept.contains { $0.id == pendingRow.id })
    }

    func testAPendingManagerIsNotOffered() {
        let pendingManager = account(
            "mgr-pending", email: "mgr@x.test", passwordSet: false, role: .manager, permissions: UserPermissions(manager: true)
        )
        let liveManager = account(
            "mgr-live", email: "live.mgr@x.test", role: .manager, permissions: UserPermissions(manager: true)
        )
        let people = ScheduleBookablePersonBuilder.build(
            operatives: [], users: [pendingManager, liveManager], projectId: UUID(), bookings: []
        )
        XCTAssertEqual(people.compactMap(\.userId), ["mgr-live"])
    }

    // MARK: (a) Quick Add on the job week grid

    func testAPendingPersonsBookingStaysOnTheGridWithoutQuickAdd() throws {
        let pending = account("pending-uid", email: "new@x.test", passwordSet: false)
        let rows = ScheduleWeekGrid.staffRows(
            operativeIds: [Booking.internalOperativeId(for: "pending-uid")],
            userIds: [],
            operatives: [],
            users: [pending]
        )
        let person = try XCTUnwrap(rows.first, "the booking is still shown")
        XCTAssertFalse(person.bookable)
        XCTAssertNil(ScheduleWeekGrid.saveTarget(for: person, jobType: .catA), "no Quick Add for a pending person")
    }

    func testAKeptPlaceholderNeverHidesTheLiveAccountOnTheGrid() throws {
        let placeholder = account("placeholder", email: "jo@x.test", passwordSet: false)
        let live = account("live-uid", email: "jo@x.test")
        let rows = ScheduleWeekGrid.staffRows(
            operativeIds: [Booking.internalOperativeId(for: "placeholder")],
            userIds: [],
            operatives: [],
            users: [placeholder, live]
        )
        let person = try XCTUnwrap(rows.first)
        XCTAssertTrue(person.bookable)
        XCTAssertNotNil(ScheduleWeekGrid.saveTarget(for: person, jobType: .catA))
    }

    // MARK: (a) Book labour and leave cover

    func testBookLabourAndLeaveCoverSkipPeopleWhoCannotBeBooked() throws {
        let labour = try source("Project Planner/Views/BookLabourFlowView.swift")
        XCTAssertTrue(labour.contains("BookablePeople.preferBookableAccount(users, found)"))
        XCTAssertTrue(labour.contains("BookablePeople.isBookable(account)"))
        // Leave cover: the rulebook leaves them out since 1.148.0 (`leaveCoverageRowsForDays`, `leavePeopleFrom`), given
        // each person's `bookablePersonRow`; `WarningRowsWordsTests` checks the rows themselves.
        let warnings = try source("Project Planner/Core/WarningsComputation.swift")
        XCTAssertTrue(warnings.contains("CanonicalBusinessEngine.leaveCoverageRowsForDays("))
        XCTAssertTrue(warnings.contains("CanonicalBusinessEngine.bookablePersonRow("))
    }

    // MARK: Export compares pay itself

    func testExportPassesPricedLinesAndPayLoaded() throws {
        // Since 1.176.0 the check is `TimesheetExportReadySheet`'s, asked when Export prepares and again of the sheet it stamps.
        let check = try source("Project Planner/Core/TimesheetExportReadySheet.swift")
        XCTAssertTrue(check.contains("lines: pricedLines,\n            payLoaded: payLoaded"))
        let invoicing = try source("Project Planner/Views/InvoicingView.swift")
        XCTAssertEqual(invoicing.components(separatedBy: "history: dayRateHistoryCollection, payLoaded: payInputsState == .loaded").count, 3)
    }

    // MARK: Pay rows and the changed-back wording

    func testAPayRowParsesAsAnyOtherRowAndTheChangeKeepsChangedBack() throws {
        let row = try XCTUnwrap(RulebookTimesheetChangeRow(json: [
            "key": "pay|b2", "type": "booking", "kind": "pay", "chipLabel": "Pay changed", "tone": "amber",
            "dayLabel": "Thu 19 Nov", "title": "J-1", "beforeText": "£250.00", "afterText": "£300.00 (pay rate / working hours changed)",
            "accessibilityLabel": "Pay changed",
        ]))
        XCTAssertEqual(row.kind, "pay")
        XCTAssertEqual(row.tone, "amber")
        let change = try XCTUnwrap(RulebookSignedTimesheetChange(json: [
            "changed": true, "reopened": true, "waitingFor": "lineManager", "payChangeMarked": true,
            "payChangeMarkerChangedBack": true,
        ]))
        XCTAssertTrue(change.payChangeMarkerChangedBack)
        XCTAssertEqual(change.scriptJSON["payChangeMarkerChangedBack"] as? Bool, true)
    }

    func testThePayOnlyNextStepNamesThePayChange() throws {
        let reason = try XCTUnwrap(CanonicalBusinessEngine.constant("TIMESHEET_NEXT_STEP_PAY_CHANGED_REASON", as: String.self))
        let step = try XCTUnwrap(CanonicalBusinessEngine.timesheetNextStep(
            sheet: [
                "operativeSignedAt": "2026-11-18T10:00:00Z",
                "managerSignedAt": "2026-11-20T10:00:00Z",
                "operativeSignedByName": "Op",
                "managerSignedByName": "Pat",
            ],
            viewerRole: "reviewer",
            selfSigned: false,
            change: [
                "changed": true, "reopened": true, "waitingFor": "lineManager", "bookingsChanged": true,
                "changedBookingIds": [String](), "addedBookingIds": [String](), "removedBookingIds": [String](),
                "snapshotGapBookingIds": [String](), "payChangedBookingIds": ["b2"], "payChangeMarked": false,
            ],
            revisionDue: false,
            revisionDueLabel: nil,
            revisionLabel: nil,
            personName: "Op",
            lineManagerName: "Pat",
            changedDayLabel: nil,
            changedBookingCount: 0,
            hasInvoiceDays: true
        ))
        XCTAssertTrue(step.text.contains(reason), step.text)
    }

    // MARK: ⚙ writes only changed fields

    func testTheBreakToggleIsWrittenOnlyWhenItChanged() {
        let stored: [String: Any] = ["id": "B1", "collection": "bookings", "timeSlot": "CUSTOM_HOURS", "workStartTime": "07:30", "workEndTime": "16:00"]
        guard case let .write(_, _, set, remove, changed)? = CanonicalBusinessEngine.timesheetReviewBookingEditWrites(
            booking: stored, startTime: "07:30", endTime: "19:00", isBreakRemoved: false, overtimeRate: nil, slotWindow: nil
        ) else { return XCTFail("expected a write") }
        XCTAssertTrue(changed)
        XCTAssertNil(set["isBreakRemoved"], "a missing toggle reads as false: nothing to write")
        XCTAssertFalse(remove.contains("isBreakRemoved"))
        guard case let .write(_, _, toggled, _, _)? = CanonicalBusinessEngine.timesheetReviewBookingEditWrites(
            booking: stored, startTime: "07:30", endTime: "16:00", isBreakRemoved: true, overtimeRate: nil, slotWindow: nil
        ) else { return XCTFail("expected a write") }
        XCTAssertEqual(toggled["isBreakRemoved"] as? Bool, true)
    }
}
