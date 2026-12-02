//
//  Rulebook1101Tests.swift
//  RULEBOOK 1.101.0 §11 (owner decision 2 Dec; web `canonical.test.ts` "1.101.0"): a new labour booking is filed under
//  the person's login account, an edit keeps the stored person id unless the person changed, and nobody gets a second
//  Operatives row. Every answer comes from the packed script through `CanonicalBusinessEngine`.
//

import XCTest
@testable import Project_Planner

@MainActor
final class Rulebook1101Tests: XCTestCase {
    private let org = "org-1101"
    private let rowId = "5B1C2D3E-4F50-4A61-8B72-93A4B5C6D7E8"
    private let otherRowId = "6C2D3E4F-5061-4B72-9C83-A4B5C6D7E8F9"

    private func account(_ id: String, email: String, org storedOrg: String? = nil, ghost: Bool = false) -> AppUser {
        var user = AppUser(id: id, email: email, organizationId: org, role: .operative, firstName: "TEST-Jo", surname: "Nel",
                           passwordSet: true)
        user.storedOrganizationId = storedOrg ?? org
        user.isGhost = ghost
        return user
    }

    private func row(_ id: String, email: String, linkedUserId: String? = nil, isActive: Bool = true) -> [String: Any] {
        [
            "id": id,
            "email": email,
            "linkedUserId": linkedUserId.map { $0 as Any } ?? NSNull(),
            "isActive": isActive,
        ]
    }

    private func context(rows: [[String: Any]], users: [AppUser]) throws -> [String: Any] {
        try XCTUnwrap(BookingPersonIdContext.context(organizationId: org, operativeRows: rows, users: users))
    }

    func testRulebookIsAtLeast1101() {
        XCTAssertNotNil(CanonicalBusinessEngine.operativeRowDuplicateMessage, "the packed script exports 1.101.0")
        XCTAssertTrue(CanonicalBusinessEngine.exportNames().contains("bookingPersonIdForWrite"))
    }

    func testNoContextWithoutAnOrganization() {
        XCTAssertNil(BookingPersonIdContext.context(organizationId: nil, operativeRows: [], users: []))
        XCTAssertNil(BookingPersonIdContext.context(organizationId: "  ", operativeRows: [], users: []))
    }

    func testANewBookingForAnOperativesRowIsFiledUnderTheLoginAccount() throws {
        let ctx = try context(rows: [row(rowId, email: "jo@example.test")], users: [account("uid-jo", email: "Jo@example.test")])
        XCTAssertEqual(CanonicalBusinessEngine.bookingPersonIdForWrite(context: ctx, candidateId: rowId), "uid-jo")
        // An account id already, and an id nobody resolves, are kept.
        XCTAssertEqual(CanonicalBusinessEngine.bookingPersonIdForWrite(context: ctx, candidateId: "uid-jo"), "uid-jo")
        XCTAssertEqual(CanonicalBusinessEngine.bookingPersonIdForWrite(context: ctx, candidateId: "nobody"), "nobody")

        let booking = Booking(operativeId: UUID(uuidString: rowId)!, projectId: UUID(), date: Date(), timeSlot: .fullDay, bookedBy: "lm")
        let filed = BookingPersonFiling.forCreate(booking, context: ctx)
        XCTAssertEqual(filed.writableOperativeId, "uid-jo")
        XCTAssertEqual(filed.storedOperativeId, "uid-jo")
        XCTAssertEqual(filed.id, booking.id, "the same booking, only its person id")
        XCTAssertEqual(filed.operativeId, Booking.internalOperativeId(for: "uid-jo"))
        // Fails open: no context, the chosen id.
        XCTAssertEqual(BookingPersonFiling.forCreate(booking, context: nil).writableOperativeId, booking.writableOperativeId)
    }

    func testAListOnlyPersonAGhostAndAnotherCompanysAccountKeepTheRowId() throws {
        let listOnly = try context(rows: [row(rowId, email: "nobody@example.test")], users: [account("uid-jo", email: "jo@example.test")])
        XCTAssertEqual(CanonicalBusinessEngine.bookingPersonIdForWrite(context: listOnly, candidateId: rowId), rowId)

        let ghost = try context(rows: [row(rowId, email: "jo@example.test")], users: [account("uid-jo", email: "jo@example.test", ghost: true)])
        XCTAssertEqual(CanonicalBusinessEngine.bookingPersonIdForWrite(context: ghost, candidateId: rowId), rowId)

        let elsewhere = try context(rows: [row(rowId, email: "jo@example.test")],
                                    users: [account("uid-jo", email: "jo@example.test", org: "other-org")])
        XCTAssertEqual(CanonicalBusinessEngine.bookingPersonIdForWrite(context: elsewhere, candidateId: rowId), rowId)

        // Review of #485: a link-only row whose email no account has keeps its row id.
        let linkOnly = try context(rows: [row(rowId, email: "old@example.test", linkedUserId: "uid-jo")],
                                   users: [account("uid-jo", email: "jo@example.test")])
        XCTAssertEqual(CanonicalBusinessEngine.bookingPersonIdForWrite(context: linkOnly, candidateId: rowId), rowId)
    }

    func testAnEditKeepsTheStoredIdUnlessThePersonChanged() throws {
        let ctx = try context(
            rows: [row(rowId, email: "jo@example.test"), row(otherRowId, email: "sam@example.test")],
            users: [account("uid-jo", email: "jo@example.test"), account("uid-sam", email: "sam@example.test")]
        )
        // The same person under their other id: the stored id stays.
        XCTAssertEqual(CanonicalBusinessEngine.bookingPersonIdForEdit(context: ctx, storedId: rowId, requestedId: "uid-jo"), rowId)
        XCTAssertEqual(CanonicalBusinessEngine.bookingPersonIdForEdit(context: ctx, storedId: "uid-jo", requestedId: rowId), "uid-jo")
        // Another person: filed under their account.
        XCTAssertEqual(CanonicalBusinessEngine.bookingPersonIdForEdit(context: ctx, storedId: rowId, requestedId: otherRowId), "uid-sam")

        var stored = Booking(operativeId: UUID(uuidString: rowId)!, projectId: UUID(), date: Date(), timeSlot: .fullDay, bookedBy: "lm")
        stored.operativeKey = rowId
        let samePerson = BookingPersonFiling.applying("uid-jo", to: stored)
        let kept = BookingPersonFiling.forEdit(samePerson, previous: stored, context: ctx)
        XCTAssertEqual(kept.writableOperativeId, rowId)
        XCTAssertEqual(kept.operativeId, stored.operativeId)
        XCTAssertTrue(BookingWritePatch.changedLabourFields(from: stored, to: kept).isEmpty, "nothing rewritten")

        let moved = BookingPersonFiling.forEdit(BookingPersonFiling.applying(otherRowId, to: stored), previous: stored, context: ctx)
        XCTAssertEqual(moved.writableOperativeId, "uid-sam")
    }

    func testASecondOperativesRowIsRefused() throws {
        let ctx = try context(
            rows: [row(rowId, email: "jo@example.test"), row(otherRowId, email: "old@example.test", linkedUserId: "uid-sam")],
            users: [account("uid-sam", email: "sam@example.test")]
        )
        // Another active row already has the email (without case).
        XCTAssertEqual(
            CanonicalBusinessEngine.operativeRowDuplicateOf(context: ctx, draftId: "new-row", email: " JO@example.test "),
            .duplicate(RulebookOperativeRowDuplicate(existingRowId: rowId, reason: "row", accountId: nil))
        )
        // The email's login account already has a row.
        XCTAssertEqual(
            CanonicalBusinessEngine.operativeRowDuplicateOf(context: ctx, draftId: "new-row", email: "sam@example.test"),
            .duplicate(RulebookOperativeRowDuplicate(existingRowId: otherRowId, reason: "account", accountId: "uid-sam"))
        )
        // Never refused: a new person, no email (a ghost), an edit that keeps its email.
        XCTAssertEqual(CanonicalBusinessEngine.operativeRowDuplicateOf(context: ctx, draftId: "new-row", email: "new@example.test"), .none)
        XCTAssertEqual(CanonicalBusinessEngine.operativeRowDuplicateOf(context: ctx, draftId: "new-row", email: ""), .none)
        XCTAssertEqual(CanonicalBusinessEngine.operativeRowDuplicateOf(context: ctx, draftId: rowId, email: "jo@example.test"), .none)
        // An inactive row with the email does not block a new one.
        let inactive = try context(rows: [row(rowId, email: "jo@example.test", isActive: false)], users: [])
        XCTAssertEqual(CanonicalBusinessEngine.operativeRowDuplicateOf(context: inactive, draftId: "new-row", email: "jo@example.test"), .none)
    }

    func testAStoreRowIsReadAsTheRulesReadIt() {
        var operative = Operative(firstName: "TEST-Jo", lastName: "Nel", email: "jo@example.test", startDate: Date())
        operative.firestoreDocumentId = rowId
        operative.linkedUserId = "uid-jo"
        let document = BookingPersonIdContext.operativeDocument(operative.catalogueOperativeRow)
        XCTAssertEqual(document?["id"] as? String, rowId)
        XCTAssertEqual((document?["data"] as? [String: Any])?["linkedUserId"] as? String, "uid-jo")

        let user = BookingPersonIdContext.userDocument(account("uid-jo", email: "jo@example.test"))
        let data = user["data"] as? [String: Any]
        XCTAssertEqual(data?["organizationId"] as? String, org)
        XCTAssertEqual(data?["passwordSet"] as? Bool, true)
        XCTAssertEqual(data?["ghost"] as? Bool, false)
    }

    func testQuickAddMatchesBookingsUnderTheRowOrTheLoginAccount() {
        let rowUUID = UUID(uuidString: rowId)!
        let ids = ScheduleWeekGrid.labourBookingIdSet(operativeIds: [rowUUID], userIds: ["uid-jo", " "])
        XCTAssertTrue(ids.contains(rowUUID))
        XCTAssertTrue(ids.contains(Booking.internalOperativeId(for: "uid-jo")))
        XCTAssertEqual(ids.count, 2)

        let underAccount = BookingPersonFiling.applying(
            "uid-jo",
            to: Booking(operativeId: rowUUID, projectId: UUID(), date: Date(), timeSlot: .fullDay, bookedBy: "lm")
        )
        XCTAssertTrue(ids.contains(underAccount.operativeId), "a booking filed under the account is still this row's person")
    }

    // MARK: Wiring (review of #331)

    private func withAdminViewer(_ body: () async throws -> Void) async rethrows {
        JobAccessContext.updateViewer(JobAccessViewer(
            role: CanonicalBusinessEngine.CanonicalStaffAccountRole(isSuperAdmin: false, isAdmin: true, isManager: false, isOperativeMode: false),
            projectsToggle: true,
            smallWorksToggle: true,
            uid: "TEST-admin",
            ids: ["TEST-admin"],
            email: "TEST-admin@x.t"
        ))
        defer { JobAccessContext.updateViewer(nil) }
        try await body()
    }

    func testAddBookingFilesTheBookingUnderTheLoginAccount() async throws {
        let ctx = try context(rows: [row(rowId, email: "jo@example.test")], users: [account("uid-jo", email: "jo@example.test")])
        try await withAdminViewer {
            let store = BookingStore()
            store.personFilingContextProvider = { _ in ctx }
            let day = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-02"))
            let booking = LogicFixtures.booking(on: day, operativeId: UUID(uuidString: rowId)!)
            _ = await store.addBooking(booking)
            let kept = try XCTUnwrap(store.bookings.first { $0.id == booking.id })
            XCTAssertEqual(kept.writableOperativeId, "uid-jo")

            let batch = LogicFixtures.booking(on: day, operativeId: UUID(uuidString: rowId)!)
            _ = await store.addBookingsReportingProblem([batch])
            XCTAssertEqual(store.bookings.first { $0.id == batch.id }?.writableOperativeId, "uid-jo")
        }
    }

    func testUpdateBookingKeepsTheStoredPersonId() async throws {
        let ctx = try context(rows: [row(rowId, email: "jo@example.test")], users: [account("uid-jo", email: "jo@example.test")])
        try await withAdminViewer {
            let store = BookingStore()
            store.personFilingContextProvider = { _ in ctx }
            let day = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-02"))
            var stored = LogicFixtures.booking(on: day, operativeId: UUID(uuidString: rowId)!)
            stored.operativeKey = rowId
            store.bookings = [stored]
            var edited = BookingPersonFiling.applying("uid-jo", to: stored)
            edited.notes = "TEST-note"
            _ = await store.updateBooking(edited)
            let after = try XCTUnwrap(store.bookings.first { $0.id == stored.id })
            XCTAssertEqual(after.writableOperativeId, rowId, "the same person: the stored id is never rewritten")
            XCTAssertEqual(after.notes, "TEST-note")
        }
    }

    func testTheDuplicateRowCheckFailsOpenWithoutAnOrganization() {
        let store = OperativeStore()
        var existing = Operative(firstName: "TEST-Jo", lastName: "Nel", email: "jo@example.test", startDate: Date())
        existing.firestoreDocumentId = rowId
        store.operatives = [existing]
        let draft = Operative(firstName: "TEST-Jo", lastName: "Again", email: "jo@example.test", startDate: Date())
        XCTAssertNil(store.duplicateRowRefusal(for: draft, previous: nil), "no organisation: logged, and the save goes ahead")
    }

    func testEditingAGroupFiledUnderTheAccountSelectsTheListPerson() {
        let rowUUID = UUID(uuidString: rowId)!
        let accountKey = Booking.internalOperativeId(for: "uid-jo")
        let person = ScheduleBookablePerson(
            operativeId: rowUUID, userId: "uid-jo", name: "TEST-Jo Nel", email: "jo@example.test",
            roleLabel: "Operative", tradeLabel: "", hasPastBookingOnProject: true, bookingIds: [rowUUID, accountKey]
        )
        let filed = BookingPersonFiling.applying(
            "uid-jo",
            to: Booking(operativeId: rowUUID, projectId: UUID(), date: Date(), timeSlot: .fullDay, bookedBy: "lm")
        )
        XCTAssertEqual(ScheduleEditPrefill.personId(for: filed, in: [person]), rowUUID, "the list person R is selected")
        // The booking it replaces is still the stored booking (its own id and person id).
        XCTAssertEqual(filed.writableOperativeId, "uid-jo")

        // Without the account on the list row, `labourBookingIds(sameAs:)` finds the owner.
        let bare = ScheduleBookablePerson(
            operativeId: rowUUID, userId: nil, name: "TEST-Jo Nel", email: "jo@example.test",
            roleLabel: "Operative", tradeLabel: "", hasPastBookingOnProject: true
        )
        XCTAssertEqual(ScheduleEditPrefill.personId(for: filed, in: [bare]) { _ in [rowUUID, accountKey] }, rowUUID)
        // Nobody on the list owns it: the booking's own id, as before.
        XCTAssertEqual(ScheduleEditPrefill.personId(for: filed, in: [bare]), filed.operativeId)
    }

    // MARK: Leave on a booking filed under the other id (review follow-up, as web #487)

    func testLeaveUnderTheRowIsFoundForABookingFiledUnderTheAccount() throws {
        var row = Operative(firstName: "TEST-Jo", lastName: "Nel", email: "jo@example.test", startDate: Date())
        row.firestoreDocumentId = rowId
        let user = account("uid-jo", email: "jo@example.test")
        let accountKey = Booking.internalOperativeId(for: "uid-jo")

        let person = BookingLeaveConflictInputs.person(operativeId: accountKey, operatives: [row], users: [user])
        XCTAssertEqual(person.id, "uid-jo")
        XCTAssertTrue(person.operativeIds.contains { $0.caseInsensitiveCompare(rowId) == .orderedSame },
                      "every id the person goes by, not only the booking's stored id: \(person.operativeIds)")

        let day = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-02"))
        let leave = HolidayBooking(
            organizationId: org, userId: nil, operativeIdRaw: rowId,
            startDate: day, endDate: day, startDayKey: "2026-11-02", endDayKey: "2026-11-02",
            status: .approved, timeSlot: .fullDay
        )
        let booking = BookingPersonFiling.applying(
            "uid-jo",
            to: Booking(operativeId: row.id, projectId: UUID(), date: day, timeSlot: .fullDay, bookedBy: "lm")
        )
        let rows = BookingLeaveConflictItems.items(
            for: booking, personName: "TEST-Jo Nel", holidays: [leave],
            operatives: [row], users: [user], policy: .default
        )
        XCTAssertFalse(rows.isEmpty, "leave stored under the Operatives row is listed for a booking under the account")

        // And the reverse: a booking under the row finds leave stored under the account.
        let accountLeave = HolidayBooking(
            organizationId: org, userId: "uid-jo",
            startDate: day, endDate: day, startDayKey: "2026-11-02", endDayKey: "2026-11-02",
            status: .approved, timeSlot: .fullDay
        )
        let rowBooking = Booking(operativeId: row.id, projectId: UUID(), date: day, timeSlot: .fullDay, bookedBy: "lm")
        XCTAssertFalse(BookingLeaveConflictItems.items(
            for: rowBooking, personName: "TEST-Jo Nel", holidays: [accountLeave],
            operatives: [row], users: [user], policy: .default
        ).isEmpty)
    }
}
