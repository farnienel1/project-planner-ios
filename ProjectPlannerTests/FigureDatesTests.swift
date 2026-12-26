import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.190.0 §1 on iOS: a stored date no calendar has (a time saved in nanoseconds) never stops a list and never
/// gives a pay figure: the reports, the Payrun Snapshot, a pay rate save and a timesheet's signature stop and say what could
/// not be read. Expected values were checked in node against the packed `canonical-business.js`.
@MainActor
final class FigureDatesTests: XCTestCase {
    private let organizationId = "TEST-ORG-DATES"
    private let nanoseconds = 1.7e18
    private let stored = Timestamp(seconds: 1_798_383_900, nanoseconds: 0)

    override func setUp() {
        super.setUp()
        SecuritySwitchContext.update(config: ["privatePay": false])
        PrivatePayOverlayReadiness.reset()
        OrganizationRulebookContext.update(from: Organization(firestoreDocumentId: organizationId, name: "TEST-Company"))
        signIn(staff("adm", .admin, UserPermissions(adminAccess: true)))
    }

    override func tearDown() {
        signIn(nil)
        OrganizationRulebookContext.update(from: nil)
        for collection in ["bookings", "managerSiteBookings", "holidayBookings", "subcontractorBookings", "operativeDayRateHistory"] {
            StoredDateReads.note(collection, organizationId: organizationId, records: [])
        }
        StoredDateReads.operativeNames = [:]
        RulebookRosterSnapshot.update([])
        SecuritySwitchContext.reset()
        super.tearDown()
    }

    private func person(_ id: String, _ firstName: String, changedFrom: EmploymentType? = nil, at: Date? = nil) -> AppUser {
        AppUser(
            id: id, email: "\(id)@site.test", organizationId: organizationId, role: .operative, firstName: firstName, surname: "Lee",
            passwordSet: true, permissions: UserPermissions(operativeMode: true), dayRate: 200, employmentType: .selfEmployed,
            employmentTypeTransitionFrom: changedFrom, employmentTypeEffectiveAt: at
        )
    }

    private func staff(_ id: String, _ role: UserRole, _ permissions: UserPermissions) -> AppUser {
        AppUser(
            id: id, email: "\(id)@site.test", organizationId: organizationId, role: role, firstName: "Sam", surname: "Hill",
            passwordSet: true, permissions: permissions
        )
    }

    /// As `UserStore.refreshJobAccessContext` does it.
    private func signIn(_ user: AppUser?) {
        SiteAuditVisibility.signedInPerson = user
        JobAccessContext.updateOwnAccount(user)
        JobAccessContext.updateViewer(user.map {
            JobAccessViewer(
                role: UserStore.staffAccountRole(for: $0), projectsToggle: false, smallWorksToggle: false,
                uid: $0.id, ids: [$0.id], email: $0.email
            )
        })
    }

    func testTheRecordsAFigureNeedsADayOf() {
        func off(_ collection: String, _ data: [String: Any]) -> Bool {
            CanonicalBusinessEngine.recordDatesOffCalendar(collection, data: data)
        }
        XCTAssertTrue(off("bookings", ["date": nanoseconds]))
        XCTAssertFalse(off("bookings", ["date": stored, "otMultiplierOverride": 1.5, "notes": String(repeating: "x", count: 200)]))
        XCTAssertTrue(off("holidayBookings", ["startDate": stored, "endDate": nanoseconds]))
        XCTAssertTrue(off("settings", ["weekStart": stored, "expenseEntries": [["date": nanoseconds, "amount": 5]]]))
        XCTAssertFalse(off("settings", ["weekStart": stored, "operativeSignedAt": 1e20]), "a signature is still a signature")
        XCTAssertFalse(off("bookings", ["date": "not a date", "notes": "12345-67"]))
    }

    /// A rate change whose day is not known is a failed read: no figure, and `payRateChangeWrites` refuses the save.
    func testAPayRateHistoryWithSuchADayIsNotGiven() throws {
        let good: (id: String, data: [String: Any]) = ("R1", ["userId": "al", "dayRate": 200, "effectiveAt": stored])
        let bad: (id: String, data: [String: Any]) = ("R2", ["userId": "al", "dayRate": 250, "effectiveAt": nanoseconds])
        XCTAssertEqual(try FirebaseBackend.payRateHistory(fromDocuments: [good]).allEntries.count, 1)
        XCTAssertThrowsError(try FirebaseBackend.payRateHistory(fromDocuments: [good, bad])) { error in
            XCTAssertEqual(error.localizedDescription, "A stored date could not be read (pay rate).", "nobody listed has that id")
        }
        signIn(nil)
        XCTAssertThrowsError(try FirebaseBackend.payRateHistory(fromDocuments: [good, bad])) { error in
            XCTAssertEqual(error.localizedDescription, CanonicalBusinessEngine.storedDateUnreadMessage)
        }
        let change = try XCTUnwrap(CanonicalBusinessEngine.payRateChangeWrites(
            userId: "al", operativeId: nil, previous: (200, "day"), next: (250, "day"), historyRowIds: nil,
            effective: Date(timeIntervalSince1970: 1_797_500_000), seedEffective: Date(timeIntervalSince1970: 1_790_000_000)
        ))
        XCTAssertNotNil(change.refusal)
        XCTAssertTrue(change.rows.isEmpty)
    }

    /// The company's bookings stay on screen; what is worked out from them is told they did not load.
    func testAWholeReadIsNotedUntilTheNextOne() {
        StoredDateReads.note("bookings", organizationId: organizationId, records: [["date": stored], ["date": nanoseconds]])
        XCTAssertTrue(PayInputsLoad.bookingDatesUnread(organizationId: organizationId))
        XCTAssertFalse(PayInputsLoad.bookingDatesUnread(organizationId: "TEST-ORG-OTHER"))
        XCTAssertFalse(StoredDateReads.hasUnread("holidayBookings", organizationId: organizationId))
        StoredDateReads.note("bookings", organizationId: organizationId, records: [["date": stored]])
        XCTAssertFalse(PayInputsLoad.bookingDatesUnread(organizationId: organizationId))
        XCTAssertFalse(PayInputsLoad.bookingDatesUnread(organizationId: nil))
    }

    // MARK: Whose record it is

    func testTheRecordsPersonAndDayAreSaid() {
        var al = person("al", "Al")
        al.formerUserIds = ["OLD-AL"]
        RulebookRosterSnapshot.update([al])
        StoredDateReads.operativeNames = ["op-1": "Jo Bell"]
        func text(_ collection: String, _ data: [String: Any]) -> String { UnreadDateRecord(collection, data: data).text }

        let rate: [String: Any] = ["userId": "old-al", "effectiveAt": nanoseconds, "effectiveDayKey": "2026-01-05"]
        XCTAssertEqual(text("operativeDayRateHistory", rate), "pay rate of Al Lee, 5 Jan 2026")
        XCTAssertEqual(text("bookings", ["operativeId": "OP-1", "date": nanoseconds]), "booking of Jo Bell", "a booking knows no other day")
        XCTAssertEqual(text("managerSiteBookings", ["userId": "al", "date": nanoseconds]), "manager's day of Al Lee")
        XCTAssertEqual(text("holidayBookings", ["userId": "al", "startDate": stored, "endDate": nanoseconds]), "annual leave of Al Lee, 27 Dec 2026")
        XCTAssertEqual(text("settings", ["userId": "al", "weekStart": 1e20, "weekStartKey": "2026-12-27"]), "timesheet of Al Lee, 27 Dec 2026")
        XCTAssertEqual(text("expenseItems", ["personUserId": "al", "date": nanoseconds]), "expense of Al Lee")
        XCTAssertEqual(text("bookings", ["operativeId": "OP-2", "date": nanoseconds]), "booking", "no name is made up")
        XCTAssertEqual(text("operativeDayRateHistory", ["userId": "al", "effectiveDayKey": "12026-01-05"]), "pay rate of Al Lee")

        let found = FigureDates.unread("bookings", [
            ["operativeId": "OP-2", "date": nanoseconds], ["operativeId": "OP-1", "date": stored], ["operativeId": "OP-1", "date": nanoseconds],
        ])
        XCTAssertEqual(FigureDates.unreadText(found), "A stored date could not be read (booking of Jo Bell and 1 more).")
        XCTAssertEqual(FigureDates.message("Not loaded.", FigureDates.unreadError(found)), "Not loaded. \(FigureDates.unreadText(found))")
        XCTAssertEqual(FigureDates.message("Not loaded.", NSError(domain: "TEST-network", code: 14)), "Not loaded.")
    }

    /// Whose rate changed and when is told to them and to whoever may see their rate; everybody else has the words of before.
    func testARateIsNamedOnlyToWhoMaySeeIt() {
        var al = person("al", "Al")
        al.assignedManagerUserIds = ["mgr"]
        al.assignedManagerUserId = "mgr"
        let mgr = staff("mgr", .manager, UserPermissions(manager: true))
        let office = staff("ops", .manager, UserPermissions(manager: true, operatives: true))
        RulebookRosterSnapshot.update([al, person("jo", "Jo"), mgr, office])
        let rate: [String: Any] = ["userId": "AL", "effectiveAt": nanoseconds, "effectiveDayKey": "2026-01-05"]
        func told(_ viewer: AppUser?, _ collection: String = "operativeDayRateHistory") -> String {
            signIn(viewer)
            return FigureDates.message("Not loaded.", FigureDates.unreadError([UnreadDateRecord(collection, data: rate)]))
        }
        let named = "Not loaded. A stored date could not be read (pay rate of Al Lee, 5 Jan 2026)."
        XCTAssertEqual(told(al), named, "their own")
        XCTAssertEqual(told(office), named, "whoever looks after the Operatives list")
        XCTAssertEqual(told(staff("adm", .admin, UserPermissions(adminAccess: true))), named)
        for viewer in [person("jo", "Jo"), mgr, nil] { XCTAssertEqual(told(viewer), "Not loaded.", viewer?.id ?? "nobody") }

        // The line manager reviews that person's timesheets and expenses.
        XCTAssertTrue(told(mgr, "expenseItems").contains("expense of Al Lee"))
        XCTAssertEqual(told(person("jo", "Jo"), "expenseItems"), "Not loaded.")
    }

    /// On another company's phone the profile of the own company is there first, perhaps an admin's.
    func testNobodyIsNamedBeforeTheProfileHereIsIn() {
        RulebookRosterSnapshot.update([person("al", "Al")])
        var visitor = staff("vis", .admin, UserPermissions(adminAccess: true))
        visitor.organizationId = "TEST-ORG-HOME"
        signIn(visitor)
        let record = UnreadDateRecord("operativeDayRateHistory", data: ["userId": "al", "effectiveAt": nanoseconds])
        XCTAssertEqual(FigureDates.unreadText([record]), CanonicalBusinessEngine.storedDateUnreadMessage)
        visitor.organizationId = organizationId
        signIn(visitor)
        XCTAssertEqual(FigureDates.unreadText([record]), "A stored date could not be read (pay rate of Al Lee).")
    }

    func testABookingIsNamedToWhoReadsThatBooking() {
        let al = person("al", "Al"), jo = person("jo", "Jo")
        RulebookRosterSnapshot.update([al, jo])
        StoredDateReads.note("bookings", organizationId: organizationId, records: ["jo", "al", "jo"].map { ["operativeId": $0, "date": nanoseconds] })
        func told(_ viewer: AppUser) -> String {
            signIn(viewer)
            return StoredDateReads.adding(to: "Not loaded.", ["bookings"], organizationId: organizationId)
        }
        XCTAssertEqual(told(al), "Not loaded. A stored date could not be read (booking of Al Lee).", "not that there are others")
        XCTAssertEqual(told(person("mo", "Mo")), "Not loaded.")
        XCTAssertEqual(
            told(staff("mgr", .manager, UserPermissions(manager: true))),
            "Not loaded. A stored date could not be read (booking of Jo Lee and 2 more)."
        )
    }

    /// What stops is as before; the message says whose booking it is, and only while it is so.
    func testSigningSaysWhoseBookingItIs() {
        RulebookRosterSnapshot.update([person("al", "Al")])
        let organization = Organization(firestoreDocumentId: organizationId, name: "TEST-Company")
        func message(failed: Bool) -> String? {
            PayInputsLoad.blockMessage(state: .loaded, organization: organization, bookings: (loaded: !failed, failed: failed))
        }
        let before = message(failed: true)
        XCTAssertNotNil(before)
        StoredDateReads.note("bookings", organizationId: organizationId, records: [["operativeId": "al", "date": nanoseconds]])
        XCTAssertEqual(message(failed: true), "\(before ?? "") A stored date could not be read (booking of Al Lee).")
        XCTAssertNil(message(failed: false))
        XCTAssertEqual(StoredDateReads.adding(to: "x", ["holidayBookings"], organizationId: organizationId), "x", "only the lists it needs")
        XCTAssertEqual(StoredDateReads.adding(to: "x", ["bookings"], organizationId: "TEST-ORG-OTHER"), "x")
        StoredDateReads.note("bookings", organizationId: organizationId, records: [["operativeId": "al", "date": stored]])
        XCTAssertEqual(message(failed: true), before)
    }

    func testARateReadIsNotedForTheSaveItRefuses() {
        RulebookRosterSnapshot.update([person("al", "Al")])
        let bad: (id: String, data: [String: Any]) = ("R2", ["userId": "al", "dayRate": 250, "effectiveAt": nanoseconds])
        XCTAssertThrowsError(try FirebaseBackend.payRateHistory(fromDocuments: [bad], organizationId: organizationId))
        XCTAssertEqual(
            StoredDateReads.adding(to: "Not saved.", ["operativeDayRateHistory"], organizationId: organizationId),
            "Not saved. A stored date could not be read (pay rate of Al Lee)."
        )
        XCTAssertNoThrow(try FirebaseBackend.payRateHistory(fromDocuments: [], organizationId: organizationId))
        XCTAssertEqual(StoredDateReads.adding(to: "Not saved.", ["operativeDayRateHistory"], organizationId: organizationId), "Not saved.")
    }

    func testAChangeOfEmploymentTypeWithoutItsDayStopsThatPersonsPay() {
        let al = person("al", "Al", changedFrom: .paye), jo = person("jo", "Jo", changedFrom: .paye, at: stored.dateValue())
        XCTAssertTrue(CanonicalBusinessEngine.employmentTypeChangeUnread(al))
        XCTAssertFalse(CanonicalBusinessEngine.employmentTypeChangeUnread(jo))
        XCTAssertFalse(CanonicalBusinessEngine.employmentTypeChangeUnread(person("mo", "Mo")))

        XCTAssertEqual(
            PrivatePayOverlayReadiness.blockMessage(scope: .forPerson(al)), PrivatePayOverlayReadiness.personFailedMessage("Al Lee")
        )
        XCTAssertEqual(PrivatePayOverlayReadiness.blockMessage(scope: .forSelf(al)), PrivatePayOverlayReadiness.ownFailedMessage)
        XCTAssertNil(PrivatePayOverlayReadiness.blockMessage(scope: .forPerson(jo)))
        XCTAssertNil(PrivatePayOverlayReadiness.blockMessage(scope: .forSelf(jo)))

        let gate = PrivatePayOverlayReadiness.reportGate(people: [jo, al])
        XCTAssertEqual(gate.status, .failed)
        XCTAssertEqual(gate.message, "Could not load pay details for Al Lee, so this report cannot be built yet. Try again.")
        XCTAssertEqual(PrivatePayOverlayReadiness.reportGate(people: [jo]).status, .ready)
        XCTAssertEqual(ReportReads.employmentTypeUnreadNames([al, jo]), ["Al Lee"])
    }

    /// The Weekly report and the Payrun Snapshot name the person whose timesheet has such a day.
    func testAReportNamesThePerson() async throws {
        let sheet = StoredReportDocument(id: "timesheet_al_1", data: ["userId": "al", "weekStart": 1e20])
        let read = await ReportReads.timesheets(of: [
            ReportReads.Person(name: "Jo Lee", userIds: ["jo"]), ReportReads.Person(name: "Al Lee", userIds: ["al"]),
        ]) { userId in userId == "al" ? [sheet] : [] }
        XCTAssertEqual(read.failedNames, ["Al Lee"])
        XCTAssertEqual(read.unreadDates.map(\.collection), ["settings"])
        XCTAssertEqual(
            try XCTUnwrap(ReportReads.check(timesheetsFailedNames: read.failedNames)).message,
            "Could not load timesheets for Al Lee, so this report cannot be built yet. Try again."
        )
    }

    /// In a list the sheet stands without figures, and Export takes nothing from it.
    func testASheetWithSuchADayHasNoFigures() throws {
        let map: [String: Any] = [
            "userId": "al", "weekStart": stored, "weekStartKey": "2026-12-27", "operativeSignedAt": stored,
            "expenseEntries": [["id": "E1", "title": "TEST-Parking", "date": nanoseconds, "amount": 40]],
        ]
        let draft = try XCTUnwrap(TimesheetDraftStore.decodeFirestoreMap(map))
        XCTAssertEqual(draft.datesUnread, true)
        XCTAssertNil(TimesheetTotalsSource.totals(lines: [], draft: draft, decided: true))
        XCTAssertNil(TimesheetDraftStore.sheet(stored: map, documentId: "timesheet_al_1798329600", prepared: draft))
        var good = map
        good["expenseEntries"] = [["id": "E1", "title": "TEST-Parking", "date": stored, "amount": 40]]
        XCTAssertNil(try XCTUnwrap(TimesheetDraftStore.decodeFirestoreMap(good)).datesUnread)
        XCTAssertNil(TimesheetDraftStore.asFirestoreMap(draft)["datesUnread"], "never stored")
    }
}
