import XCTest
@testable import Project_Planner

/// RULEBOOK 1.189.0 §8 on iOS: the rate and employment type of somebody whose own company is another one come from the pay
/// profile of the open company, with private pay on and off. For everybody else nothing changes. Expected values were
/// checked in node against the packed `canonical-business.js`.
@MainActor
final class OtherCompanyPayTests: XCTestCase {
    private let open = "TEST-open"

    override func setUp() {
        super.setUp()
        SecuritySwitchContext.reset()
        PrivatePayOverlayReadiness.reset()
    }

    override func tearDown() {
        SecuritySwitchContext.reset()
        PrivatePayOverlayReadiness.reset()
        super.tearDown()
    }

    private func person(_ id: String = "U-VIS", home: String?, type: EmploymentType = .paye) -> AppUser {
        var user = LogicFixtures.selfEmployedUser(id: id, email: "\(id.lowercased())@site.example", dayRate: 250)
        user.organizationId = open
        user.storedOrganizationId = home
        user.payBasis = "day"
        user.employmentType = type
        return user
    }

    private func date(_ key: String) -> Date { OrganizationRulebookContext.date(fromDayKey: key)! }

    // MARK: Whose pay it is

    func testOnlySomebodyWithAnotherOwnCompanyIsAVisitor() {
        XCTAssertTrue(OtherCompanyPay.isVisitor(home: "TEST-B", organizationId: open))
        for home in [open, "", nil] { XCTAssertFalse(OtherCompanyPay.isVisitor(home: home, organizationId: open)) }
        for privatePay in [true, false] {
            XCTAssertTrue(OtherCompanyPay.keptInProfile(home: "TEST-B", organizationId: open, privatePay: privatePay))
            XCTAssertEqual(OtherCompanyPay.keptInProfile(home: open, organizationId: open, privatePay: privatePay), privatePay)
        }
    }

    func testPeopleOfTheOpenCompanyAreReturnedAsTheyWere() {
        let roster = [person("U-1", home: open), person("U-2", home: nil)]
        let profiles: [String: [String: Any]] = ["U-1": ["payBasis": "day", "dayRate": 1], "U-2": ["dayRate": 2]]
        let stripped = OtherCompanyPay.withoutAccountPay(roster, organizationId: open)
        XCTAssertEqual(stripped, roster)
        XCTAssertEqual(OtherCompanyPay.layingProfiles(stripped, profiles: profiles), roster)
        XCTAssertEqual(OtherCompanyPay.marked(roster, waitingIds: ["u-1"], failedIds: ["u-2"]), roster)
        XCTAssertNil(OtherCompanyPay.saveRefusal(roster[0]))
        XCTAssertEqual(roster[0].employmentTypeTitle(), "PAYE")
    }

    func testAVisitorHasThisCompanysPayOrNone() {
        // One account for both sides: each new one is made at another moment (`createdAt`).
        let account = person(home: "TEST-B")
        for privatePay in [true, false] {
            SecuritySwitchContext.update(config: ["privatePay": privatePay])
            let stripped = OtherCompanyPay.withoutAccountPay([account], organizationId: open)
            XCTAssertNil(stripped[0].dayRate)
            XCTAssertNil(stripped[0].payBasis)
            XCTAssertEqual(stripped[0].employmentTypeTitle(), "Loading…")

            let none = OtherCompanyPay.marked(stripped, waitingIds: [], failedIds: [])[0]
            XCTAssertTrue(none.employmentTypeNotChosenHere)
            XCTAssertEqual(none.employmentTypeTitle(), "Not set")
            XCTAssertFalse(none.isSelfEmployedHere)

            let profile: [String: Any] = ["payBasis": "hourly", "hourlyRate": 21, "employmentType": "self_employed"]
            let laid = OtherCompanyPay.layingProfiles(stripped, profiles: ["U-VIS": profile])
            let here = OtherCompanyPay.marked(laid, waitingIds: [], failedIds: [])[0]
            XCTAssertEqual(here.hourlyRate, 21)
            XCTAssertNil(here.dayRate, "never the £250 of the other company")
            XCTAssertEqual(here.employmentType, .selfEmployed)
            XCTAssertFalse(here.employmentTypeNotChosenHere)
            XCTAssertTrue(here.isSelfEmployedHere)
            XCTAssertEqual(here.withAccountPay, account, "the account's own pay is kept aside")
        }
    }

    /// The copy saved on this phone holds the account as stored, so a switch to their own company finds their pay there.
    func testTheSavedCopyHoldsTheAccountsPay() throws {
        let account = person(home: "TEST-B")
        let stripped = OtherCompanyPay.withoutAccountPay([account], organizationId: open)
        let read = try JSONDecoder().decode([AppUser].self, from: JSONEncoder().encode(stripped))
        XCTAssertEqual(read[0].dayRate, 250)
        XCTAssertEqual(read[0].payBasis, "day")
        XCTAssertEqual(read[0].employmentType, .paye)
    }

    // MARK: A read that failed

    func testPayThatWasNotReadIsNeverSaved() {
        func refusal(_ read: OtherCompanyPayMark.Read) -> String? {
            var record = person(home: "TEST-B").payShown(with: nil, privatePay: false, organizationId: open)
            record.otherCompanyPay?.read = read
            return OtherCompanyPay.saveRefusal(record)
        }
        XCTAssertNil(refusal(.known))
        XCTAssertEqual(refusal(.failed), CanonicalBusinessEngine.payNotReadMessage)
        XCTAssertEqual(refusal(.waiting), CanonicalBusinessEngine.payNotReadMessage)
        XCTAssertEqual(refusal(.refused), UserStore.payChangeRefusedMessage)
    }

    func testPayScreensWaitForAVisitorOnly() {
        let vic = person(home: "TEST-B"), own = person("U-OWN", home: open)
        func message(_ user: AppUser, _ visitors: VisitorPayReadiness) -> String? {
            PrivatePayOverlayReadiness.blockMessage(
                scope: .forPerson(user), switchesKnown: true, privatePay: false, own: .ready, roster: .ready, visitors: visitors
            )
        }
        XCTAssertEqual(message(vic, VisitorPayReadiness(waitingIds: ["u-vis"])), PrivatePayOverlayReadiness.loadingMessage)
        XCTAssertNotNil(message(vic, VisitorPayReadiness(failedIds: ["u-vis"])))
        XCTAssertNil(message(vic, VisitorPayReadiness()))
        XCTAssertNil(message(own, VisitorPayReadiness(waitingIds: ["u-vis"])))

        func gate(_ people: [AppUser], _ visitors: VisitorPayReadiness) -> ReportPayGate {
            PrivatePayOverlayReadiness.reportGate(
                people: people, switchesKnown: true, privatePay: false, roster: .ready, failedPersonIds: [], visitors: visitors
            )
        }
        XCTAssertEqual(gate([own, vic], VisitorPayReadiness(failedIds: ["u-vis"])).status, .failed)
        XCTAssertEqual(gate([own], VisitorPayReadiness(failedIds: ["u-vis"])).status, .ready)
    }

    // MARK: The signed-in person's level here

    /// An admin here whose row on the people list still has the level of their own company: whose pay is read follows the
    /// profile they use here, so a report never waits for pay nobody asked for.
    func testPayIsReadForTheLevelHere() {
        var listed = person("U-ME", home: "TEST-B")
        listed.formerUserIds = ["U-OLD"]
        var session = person("U-ME", home: nil)
        session.role = .admin
        session.permissions = UserPermissions(adminAccess: true)
        let vic = person(home: "TEST-B")
        func plan(_ reader: AppUser) -> RulebookPayProfileReadPlan {
            let roster = [listed, vic].map(\.payAccessSubject)
            return CanonicalBusinessEngine.payProfileReadPlan(viewer: reader.payAccessSubject, subjects: [vic.payAccessSubject], roster: roster)
        }
        XCTAssertEqual(plan(listed), .documents(["U-ME"]))
        let reader = OtherCompanyPay.reader(listed: listed, session: session, organizationId: open)
        XCTAssertEqual(plan(reader), .all)
        XCTAssertEqual(reader.formerUserIds, ["U-OLD"], "who they are stays as listed")
        XCTAssertTrue(OtherCompanyPay.levelChanged(from: listed, to: session))

        // In their own company there is no such profile, and one of somebody else or of another company is never used.
        XCTAssertEqual(OtherCompanyPay.reader(listed: listed, session: nil, organizationId: open), listed)
        XCTAssertEqual(OtherCompanyPay.reader(listed: vic, session: session, organizationId: open), vic)
        XCTAssertEqual(OtherCompanyPay.reader(listed: listed, session: session, organizationId: "TEST-C"), listed)
        var seen = listed
        seen.lastSeenAt = date("2026-11-02")
        XCTAssertFalse(OtherCompanyPay.levelChanged(from: listed, to: seen), "nothing is read again for another change")
    }

    /// Every reload puts the profile of their own company first: pay already shown stays, and is read again only when the
    /// level here is another one than it was read for.
    func testPayIsReadAgainOnlyForAnotherLevelHere() {
        let listed = person("U-ME", home: "TEST-B")
        var here = listed
        here.role = .admin
        here.permissions = UserPermissions(adminAccess: true)
        var home = here
        home.organizationId = "TEST-B"
        func again(_ last: AppUser?, _ next: AppUser?, _ profile: AppUser) -> Bool {
            OtherCompanyPay.readsAgain(last: last, next: next, profile: profile, organizationId: open)
        }
        XCTAssertTrue(again(listed, here, here), "read before the level here was known")
        XCTAssertFalse(again(listed, here, home), "the profile of their own company says nothing")
        XCTAssertFalse(again(here, here, home))
        XCTAssertFalse(again(here, here, here), "a reload")
        XCTAssertTrue(again(here, listed, listed), "no longer an admin here")
        XCTAssertFalse(again(nil, here, here), "nothing was read yet")
        XCTAssertFalse(again(person("U-OLD", home: nil), here, here), "somebody else")
    }

    // MARK: Edit user

    func testARateNeedsATypeHere() {
        let opened = person(home: "TEST-B").payShown(with: nil, privatePay: false, organizationId: open)
        func error(_ amount: Double?, typeChosen: Bool) -> String? {
            PayRateRequiredRulebook.error(
                employmentType: .selfEmployed, payBasis: "day", amount: amount, opened: opened, openOrganizationId: open, typeChosen: typeChosen
            )
        }
        XCTAssertNil(error(nil, typeChosen: false), "their name can be saved")
        XCTAssertEqual(error(200, typeChosen: false), "Choose PAYE or self-employed. The rate is saved together with it.")
        XCTAssertNil(error(200, typeChosen: true))
    }

    // MARK: The overtime list and the Payrun Snapshot

    func testNobodyIsCalledSelfEmployedWithoutAType() {
        var vic = person(home: "TEST-B", type: .paye).payShown(with: nil, privatePay: false, organizationId: open)
        XCTAssertEqual(vic.selfEmployedSentence(name: "Vic Lee", "x"), "Vic Lee's employment type is not set: x")
        XCTAssertEqual(PayrunSnapshotPeople.person(vic)["employmentTypeNotChosen"] as? Bool, true)
        vic.otherCompanyPay?.read = .failed
        XCTAssertEqual(vic.selfEmployedSentence(name: "Vic Lee", "x"), CanonicalBusinessEngine.payNotReadMessage)
        let own = person("U-OWN", home: open, type: .selfEmployed)
        XCTAssertTrue(own.isSelfEmployedHere)
        XCTAssertEqual(own.selfEmployedSentence(name: "Olive Lee", "x"), "Olive Lee is self-employed: x")
        XCTAssertNil(PayrunSnapshotPeople.person(own)["employmentTypeNotChosen"])
    }

    // MARK: The timesheet

    private func collect(
        _ user: AppUser, _ bookings: [Booking], operative: Operative, history: OperativeDayRateHistoryCollection = .empty
    ) -> TimesheetPayrollSummary {
        TimesheetPayrollCollector.collectUncached(
            for: user, in: date("2026-11-02")...date("2026-11-08"), bookings: bookings, managerBookings: [],
            operatives: [operative], projects: [], smallWorks: [], history: history, policy: .default
        )
    }

    private func booking(_ dayKey: String, _ operative: Operative) -> Booking {
        Booking(operativeId: operative.id, projectId: UUID(), date: date(dayKey), timeSlot: .fullDay, bookedBy: "TEST-Admin")
    }

    private func linkedRow(_ user: AppUser) -> Operative {
        var row = LogicFixtures.operative(id: UUID(), email: user.email, dayRate: 0)
        row.dayRate = nil
        return row
    }

    func testAPayChangeOfThisCompanyDecidesTheDay() {
        let vic = person(home: "TEST-B").payShown(with: nil, privatePay: false, organizationId: open)
        let row = OperativeDayRateHistoryEntry(
            id: UUID(), userId: vic.id, operativeId: nil, dayRate: 180, effectiveAt: date("2026-11-04"), createdAt: date("2026-11-04")
        )
        let history = OperativeDayRateHistoryCollection(byUserId: [vic.id: [row]], byOperativeId: [:])
        func covers(_ day: String) -> Bool {
            PayrollRateResolver.payChangeCoversDay(user: vic, operative: nil, on: date(day), history: history, personOperativeIds: [])
        }
        XCTAssertFalse(covers("2026-11-03"))
        XCTAssertTrue(covers("2026-11-04"))
    }

    func testADayWithoutARateIsSaidBeforeSigning() {
        let vic = person(home: "TEST-B").payShown(with: nil, privatePay: false, organizationId: open)
        let row = linkedRow(vic)
        let summary = collect(vic, [booking("2026-11-02", row), booking("2026-11-03", row)], operative: row)
        XCTAssertEqual(summary.lineItems.count, 2)
        XCTAssertTrue(summary.lineItems.allSatisfy { $0.rateMissing && $0.payNotCompared && $0.amount == 0 })
        XCTAssertEqual(
            TimesheetLinesAsSigned.rateMissingNote(summary.lineItems), "Rate not set for 2 days, so the total does not include them."
        )

        var own = person("U-OWN", home: open, type: .selfEmployed)
        own.dayRate = nil
        let ownRow = linkedRow(own)
        let ownLines = collect(own, [booking("2026-11-02", ownRow)], operative: ownRow).lineItems
        XCTAssertFalse(ownLines.contains { $0.rateMissing || $0.payNotCompared }, "nothing new for people of the open company")
        XCTAssertNil(TimesheetLinesAsSigned.rateMissingNote(ownLines))
    }

    /// Signed at £250 while the other company's rate was read: the sheet keeps that amount until a pay change here covers
    /// the day.
    func testASignedSheetKeepsItsFigures() throws {
        let vic = person(home: "TEST-B").payShown(with: nil, privatePay: false, organizationId: open)
        let row = linkedRow(vic)
        let bookings = [booking("2026-11-02", row)]
        let live = collect(vic, bookings, operative: row)
        let signedAt = Date(timeIntervalSince1970: 1_794_787_200)
        var draft = TimesheetDraft()
        XCTAssertEqual(asSigned(live, draft, bookings).workAmount, 0, "nobody signed: today's lines")

        draft.operativeSignedAt = signedAt
        draft.operativeSignedBookingsSignedAt = signedAt
        draft.operativeSignedBookingsAt = signedAt
        var record = try XCTUnwrap(SignedTimesheetChanges.record(lines: live.lineItems, bookings: bookings, managerBookings: []))
        XCTAssertEqual(record.count, 1)
        record[0].amountPence = 25000
        draft.operativeSignedBookings = record

        let shown = asSigned(live, draft, bookings)
        XCTAssertEqual(shown.workAmount, 250, accuracy: 0.001)
        XCTAssertFalse(shown.lineItems[0].rateMissing)
        XCTAssertEqual(live.workAmount, 0, "what is compared keeps today's lines")
        XCTAssertEqual(asSigned(live, draft, bookings, waitingFor: "person").workAmount, 0, "to be signed again: today's lines")
    }

    private func asSigned(
        _ summary: TimesheetPayrollSummary, _ draft: TimesheetDraft, _ bookings: [Booking], waitingFor: String? = nil
    ) -> TimesheetPayrollSummary {
        summary.asSigned(draft: draft, waitingFor: waitingFor, bookings: bookings, managerBookings: [])
    }
}
