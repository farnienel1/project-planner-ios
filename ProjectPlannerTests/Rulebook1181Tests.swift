import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.181.0 on iOS (web hand-off notes v1.181.0, points 2 to 11). Expected values were checked in node against
/// the packed `canonical-business.js`; the rules' own samples run in `DailyOverviewDayContractTests`.
@MainActor
final class Rulebook1181Tests: XCTestCase {
    private let open = "TEST-open"

    private func user(
        _ id: String, _ firstName: String, _ surname: String = "Lee", manager: Bool = false, managers: [String] = []
    ) -> AppUser {
        AppUser(
            id: id, email: "\(id.lowercased())@site.example", organizationId: open, role: manager ? .manager : .operative,
            firstName: firstName, surname: surname, passwordSet: true,
            permissions: UserPermissions(manager: manager, operativeMode: !manager), assignedManagerUserIds: managers
        )
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: 2. Money as typed

    func testACommaIsAThousandsCommaAndAnUnclearAmountIsRefused() {
        XCTAssertEqual(CanonicalBusinessEngine.typedMoney("1,250"), RulebookTypedMoney(amount: 1250, error: nil))
        XCTAssertEqual(CanonicalBusinessEngine.typedMoney("1,250.50").amount, 1250.5)
        XCTAssertEqual(CanonicalBusinessEngine.typedMoney("0").amount, 0)
        XCTAssertEqual(CanonicalBusinessEngine.typedMoney(""), RulebookTypedMoney(amount: nil, error: nil))
        for unclear in ["1,25", "18,50", "1.250,50", "250/day", "-5"] {
            let answer = CanonicalBusinessEngine.typedMoney(unclear)
            XCTAssertNil(answer.amount, unclear)
            XCTAssertEqual(answer.error, CanonicalBusinessEngine.typedMoneyUnclearMessage, unclear)
        }
    }

    /// An old rate of 18.375 opens in full and is saved as it was; only a changed text is read as typed.
    func testAStoredRateOpensInFullAndIsNotRounded() {
        XCTAssertEqual(CanonicalBusinessEngine.moneyFieldText(18.375, usual: "18.38"), "18.375")
        XCTAssertEqual(CanonicalBusinessEngine.moneyFieldText(200, usual: "200.00"), "200.00")
        XCTAssertEqual(CanonicalBusinessEngine.typedMoney("18.375", stored: 18.375).amount, 18.375)
        XCTAssertEqual(CanonicalBusinessEngine.typedMoney("18.38", stored: 18.375).amount, 18.38)
        XCTAssertNotNil(CanonicalBusinessEngine.typedMoney("18.375").error, "nobody types three decimals")
        XCTAssertNil(CanonicalBusinessEngine.typedMoney("", stored: 18.375).amount, "an emptied field is empty")
    }

    /// The cost of a variation line is money, its quantity is not; a stored cost with many decimals still counts.
    func testAVariationCostIsMoneyAndItsQuantityIsNot() {
        XCTAssertEqual(
            CanonicalBusinessEngine.variationCustomLineError(name: "Crane", quantity: "1", cost: .typed("1,25")),
            CanonicalBusinessEngine.typedMoneyUnclearMessage
        )
        XCTAssertNil(CanonicalBusinessEngine.variationCustomLineError(name: "Crane", quantity: "2,5", cost: .typed("1,250")))
        XCTAssertNil(CanonicalBusinessEngine.variationCustomLineError(name: "Crane", quantity: "2", cost: .stored(12.3456)))
        XCTAssertEqual(CanonicalBusinessEngine.variationLineTotal(quantity: "2,5", cost: .typed("1,250")), 3125)
        XCTAssertEqual(CanonicalBusinessEngine.variationLineTotal(quantity: "2", cost: .stored(12.3456)), 24.69)
    }

    // MARK: 3. Hours each

    func testTheHoursButtonsAreTheCompanysWorkingHours() {
        func buttons(_ start: String, _ end: String) -> [String] {
            var policy = OrgPayrollTimePolicy.default
            policy.standardDayStart = start
            policy.standardDayEnd = end
            policy.paidHoursDerived = true
            return CanonicalBusinessEngine.variationHourShortcuts(policy: policy, dayKey: "2026-12-21").map { "\($0.label) \($0.hours)" }
        }
        XCTAssertEqual(buttons("08:00", "16:30"), ["Half day 4.0", "Full day 8.0", "Day + 2 10.0"])
        XCTAssertEqual(buttons("08:00", "17:30"), ["Half day 4.5", "Full day 9.0", "Day + 2 11.0"])
    }

    // MARK: 4. New task (unchanged: it already starts with the person)

    func testANewTaskStartsWithThePerson() throws {
        XCTAssertTrue(try source("Project Planner/Views/ProjectDetailView.swift").contains("@State private var includeSelf = true"))
    }

    // MARK: 5. The time on an audit photo

    func testThePhotoStampIsInTheCompanysTimeZone() {
        let taken = Date(timeIntervalSince1970: 1_797_861_900)
        XCTAssertEqual(CanonicalBusinessEngine.siteAuditPhotoStampText(takenAt: taken, timeZone: "Europe/London"), "21 Dec 2026, 14:05")
        XCTAssertEqual(CanonicalBusinessEngine.siteAuditPhotoStampText(takenAt: taken, timeZone: "Australia/Sydney"), "22 Dec 2026, 01:05")
    }

    // MARK: 6. Who a deadline may be given to

    /// Everybody active, those on the job first, also when a booking or a task names the person's catalogue row.
    func testDeadlinePeople() throws {
        let job = UUID()
        let rowId = UUID()
        var left = user("U-LEFT", "Left")
        left.isActive = false
        var zed = user("U-ZED", "Zed")
        zed.tradeTypePreset = StaffTradeType.electrician.rawValue
        let day = Date(timeIntervalSince1970: 1_797_861_900)
        let cancelled = Booking.internalOperativeId(for: "U-BOB")
        let input = WorkAccess.deadlinePeopleInput(
            projectId: job,
            users: [user("U-BOB", "Bob"), zed, user("U-ANN", "Ann", manager: true), user("U-KIM", "Kim"), left],
            claimedEmails: nil,
            operatives: [Operative(id: rowId, firstName: "Zed", lastName: "Lee", email: "u-zed@site.example", startDate: day)],
            managers: [],
            bookings: [
                Booking(operativeId: rowId, projectId: job, date: day, timeSlot: .fullDay, bookedBy: "TEST"),
                Booking(operativeId: cancelled, projectId: job, date: day, timeSlot: .fullDay, bookedBy: "TEST", status: .cancelled),
            ],
            managerSiteBookings: [
                ManagerSiteBooking(userId: "U-ANN", date: day, timeSlot: .fullDay, locationType: .project, locationId: job),
                ManagerSiteBooking(userId: "U-KIM", date: day, timeSlot: .fullDay, locationType: .project, locationId: UUID()),
            ],
            tasks: []
        )
        let people = try XCTUnwrap(CanonicalBusinessEngine.deadlinePeopleForJob(input))
        XCTAssertEqual(people.map(\.name), ["Ann Lee", "Zed Lee", "Bob Lee", "Kim Lee"])
        XCTAssertEqual(people.map(\.isLive), [true, true, false, false])
        XCTAssertEqual(people.map(\.subtitle), ["On this job", "On this job · Electrician", "Operative", "Operative"])
    }

    // MARK: 7. Resend

    private func invitation(_ id: String, at seconds: Int64, used: Bool = false) -> [String: Any] {
        InvitationDocument.openInvitationRow(id: id, data: [
            "isUsed": used, "role": "operative", "firstName": "Sam", "createdAt": Timestamp(seconds: seconds, nanoseconds: 0),
        ])
    }

    /// The newest open invitation is sent again; without one, today's way (a new link) is kept.
    func testResendSendsTheOpenInvitationAgain() {
        XCTAssertEqual(CanonicalBusinessEngine.pickOpenInvitation([
            invitation("older", at: 1_797_000_000), invitation("newer", at: 1_797_500_000), invitation("used", at: 1_797_900_000, used: true),
        ]), "newer")
        XCTAssertNil(CanonicalBusinessEngine.pickOpenInvitation([invitation("used", at: 1_797_900_000, used: true)]))
        XCTAssertNil(CanonicalBusinessEngine.pickOpenInvitation([]))
    }

    // MARK: 8. The delete question

    func testTheDeleteQuestionSaysWhatHappensToTheBookings() {
        func question(_ first: String, _ surname: String, _ email: String, _ manages: Bool? = nil) -> String {
            CanonicalBusinessEngine.deleteUserQuestionText(firstName: first, surname: surname, email: email, actorManagesOperatives: manages)
        }
        let elsewhere = "If they also work for another company on Project Planner, they lose their access there too."
        let fromToday = "Their bookings from today on are removed; past ones stay. \(elsewhere) This cannot be undone."
        XCTAssertEqual(question("Sam", "Lee", "sam@site.example"), "Delete Sam Lee? \(fromToday)")
        XCTAssertEqual(question("Sam", "Lee", "sam@site.example", false), "Delete Sam Lee? \(fromToday)")
        XCTAssertEqual(
            question("Sam", "Lee", "sam@site.example", true),
            "Delete Sam Lee? Their bookings from tomorrow on are removed; today's and past ones stay. \(elsewhere) This cannot be undone."
        )
        // 1.200.0: their account stays when their own company is another one, or when only the Operatives entry goes.
        XCTAssertEqual(
            CanonicalBusinessEngine.deleteUserQuestionText(
                firstName: "Sam", surname: "Lee", email: "sam@site.example", actorManagesOperatives: false, onlyLeavesThisCompany: true
            ),
            "Delete Sam Lee? Their bookings from today on are removed; past ones stay. This cannot be undone."
        )
        XCTAssertEqual(question("", "", "sam@site.example"), "Delete sam@site.example? \(fromToday)")
        XCTAssertEqual(question("Sam", "", ""), "Delete Sam? \(fromToday)", "a person without an email")
        XCTAssertEqual(question("", "", ""), "Delete this person? \(fromToday)")
    }

    // MARK: 9. After a line manager signs

    /// One row to the person and one to each other line manager, all of them opening the person's sheet.
    func testTheOtherLineManagersRowOpensThePersonsSheet() throws {
        OrganizationRulebookContext.update(from: nil) // Europe/London, whatever another test left open
        let sam = user("U-SAM", "Sam", managers: ["U-ANN", "U-BEN"])
        let ann = user("U-ANN", "Ann", "Smith", manager: true)
        let roster = RulebookPeople.roster([sam, ann, user("U-BEN", "Ben", "Hall", manager: true)])
        let start = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-12-01"))
        let end = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-12-15"))
        let rows = TimesheetSignatureNotices.signedNotices(
            subject: sam, signer: RulebookPeople.person(ann), signedByName: "Ann Smith", weekStart: start, weekEnd: end,
            signature: TimesheetSignatureNotices.Signature(revision: nil, signedAt: Date(timeIntervalSince1970: 1_797_500_000)),
            roster: roster
        )
        XCTAssertEqual(rows.map(\.userId), ["U-SAM", "U-BEN"])
        XCTAssertEqual(rows.map(\.type), ["timesheet_signed_by_manager", "line_manager_peer_update"])
        XCTAssertEqual(rows.map(\.deepLinkUserId), ["U-SAM", "U-SAM"])
        XCTAssertEqual(rows.map(\.deepLinkWeekStart), [start, start])
        XCTAssertEqual(rows.last?.message, "Ann Smith signed: Sam Lee's timesheet (1 – 15 December 2026)")
        XCTAssertTrue(rows.allSatisfy { UUID(uuidString: $0.id) != nil && AppNotification.NotificationType(rawValue: $0.type) != nil })
        XCTAssertEqual(rows.first?.id, "9C688C7D-C61C-4415-8A2A-B04A94013E7C", "the same row as web's")
    }

    // MARK: 10. Under a grey "Generate Timesheet"

    func testTheLineUnderAGreyGenerateTimesheet() {
        func line(_ signed: Bool, _ lineManager: Bool, signedOff: Bool = false, loading: String? = nil, _ change: [String: Any]? = nil) -> String? {
            CanonicalBusinessEngine.timesheetGenerateButtonReason(
                signed: signed, lineManagerSigns: lineManager, signedOff: signedOff, loadingText: loading,
                change: RulebookSignedTimesheetChange(json: change)
            )
        }
        XCTAssertEqual(line(false, true), "Add any expenses or price work, then sign your timesheet. Your line manager will counter-sign before you can generate it.")
        XCTAssertEqual(line(true, true), "Timesheet pending manager signature — Generate Timesheet unlocks after your line manager counter-signs.")
        XCTAssertEqual(line(true, false), "Re-sign your timesheet to generate it.")
        XCTAssertEqual(
            line(true, true, ["changed": true, "reopened": true, "bookingsChanged": true, "waitingFor": "person"]),
            "Bookings changed since you signed — review and sign again to unlock Generate Timesheet."
        )
        XCTAssertEqual(
            line(true, true, ["changed": true, "reopened": true, "bookingsChanged": false, "lateExtrasWaiting": true]),
            "Added after sign-off — waiting for your line manager"
        )
        let checking = SignedTimesheetCheckAvailability.checkingMessage
        XCTAssertEqual(line(true, true, signedOff: true, loading: checking), checking)
        XCTAssertNil(line(true, true, signedOff: true), "no line when it can be pressed")
    }

    /// Point 21: grey, with the reason, while a signed copy that was saved empty waits for its rebuild.
    func testGenerateTimesheetIsGreyWhileTheSignedCopyIsRebuilt() {
        func line(lineManager: Bool, signedOff: Bool = true, rebuilt: Bool = true) -> String? {
            CanonicalBusinessEngine.timesheetGenerateButtonReason(
                signed: true, lineManagerSigns: lineManager, signedOff: signedOff, loadingText: nil,
                beingRebuilt: rebuilt, change: nil
            )
        }
        XCTAssertEqual(line(lineManager: true), "Being rebuilt from your bookings — your line manager's next visit saves it.")
        XCTAssertEqual(line(lineManager: false), "Being rebuilt from your bookings — these figures stand until it's re-signed.")
        XCTAssertNil(line(lineManager: true, rebuilt: false), "the button can be pressed again once it is saved")
        XCTAssertEqual(line(lineManager: false, signedOff: false), "Re-sign your timesheet to generate it.", "not signed off: the line it had")
    }

    // MARK: 11. Somebody who also works for another company

    private func visitor(home: String?) -> AppUser {
        var person = user("U-VIS", "Vic")
        person.storedOrganizationId = home
        person.payBasis = "hourly"
        person.hourlyRate = 18.375
        return person
    }

    func testAnotherCompanysRateIsNotShown() {
        let shown = visitor(home: "TEST-home").payShown(with: nil, privatePay: true, organizationId: open)
        XCTAssertNil(shown.payBasis)
        XCTAssertNil(shown.hourlyRate)
        XCTAssertNil(UserStore.storedPay(of: shown).amount, "the field opens empty")
        for home in [open, nil] {
            let own = visitor(home: home).payShown(with: nil, privatePay: true, organizationId: open)
            XCTAssertEqual(own.hourlyRate, 18.375)
            XCTAssertEqual(own.payBasis, "hourly")
        }
    }

    /// A read that failed says nothing about the rate. 1.184.0: for them the pay profile of this company the roster holds
    /// answers, so an hourly rate here never turns into a day rate; without one no rate is shown, never the other
    /// company's. Everybody else's row is kept.
    func testAProfileThatCouldNotBeRead() async {
        var person = visitor(home: "TEST-home")
        person.formerUserIds = ["U-OLD"]
        let subject = person
        func record(
            _ reads: [String: PayProfileAnswer], of person: AppUser? = nil, held: [String: [String: Any]] = [:]
        ) async -> AppUser {
            await UserStore.payEditorRecord(
                for: person ?? subject, privatePay: true, organizationId: open, held: held
            ) { reads[$0] ?? .absent }
        }
        let held: [String: [String: Any]] = ["U-VIS": ["payBasis": "hourly", "hourlyRate": 21]]
        for unread in [["U-VIS": .unread], ["U-OLD": .unread], ["U-VIS": .refused]] as [[String: PayProfileAnswer]] {
            let kept = await record(unread, held: held)
            XCTAssertEqual(kept.hourlyRate, 21)
            XCTAssertEqual(UserStore.storedPay(of: kept).basis, "hourly")
            let unknown = await record(unread)
            XCTAssertNil(UserStore.storedPay(of: unknown).amount, "never the other company's rate")
            let own = visitor(home: open)
            let ownKept = await record(unread, of: own, held: held)
            XCTAssertEqual(ownKept, own, "people of the open company: the row is kept")
        }
        for reads in [[:], ["U-OLD": .refused]] as [[String: PayProfileAnswer]] {
            let noProfile = await record(reads)
            XCTAssertNil(noProfile.hourlyRate, "no profile here: the other company's rate is left out")
        }
        let stored = await record(["U-VIS": .unread, "U-OLD": .stored(["payBasis": "hourly", "hourlyRate": 20])])
        XCTAssertEqual(stored.hourlyRate, 20)
    }

    /// Their name can be saved without a rate here; taking the rate away or changing the type still needs one.
    func testANewNameCanBeSavedForThem() {
        let opened = visitor(home: "TEST-home").payShown(with: nil, privatePay: true, organizationId: open)
        func error(_ type: EmploymentType, _ amount: Double?, _ record: AppUser) -> String? {
            PayRateRequiredRulebook.error(
                employmentType: type, payBasis: UserStore.storedPay(of: record).basis, amount: amount, opened: record, openOrganizationId: open
            )
        }
        XCTAssertNil(error(opened.employmentType, nil, opened))
        XCTAssertNil(error(opened.employmentType, 200, opened))
        XCTAssertNotNil(error(opened.employmentType, 0, opened))
        let own = visitor(home: open).payShown(with: nil, privatePay: true, organizationId: open)
        XCTAssertNotNil(error(own.employmentType, nil, own), "people of the open company need a rate as before")
    }

    func testTheirFirstRateIsOneHistoryRow() throws {
        let opened = visitor(home: "TEST-home").payShown(with: nil, privatePay: true, organizationId: open)
        let previous = UserStore.storedPay(of: opened)
        let answer = try XCTUnwrap(CanonicalBusinessEngine.payRateChangeWrites(
            userId: opened.id, operativeId: nil, previous: (previous.amount, previous.basis), next: (200, "day"), historyRowIds: [],
            effective: Date(timeIntervalSince1970: 1_797_500_000), seedEffective: Date(timeIntervalSince1970: 1_790_000_000)
        ))
        XCTAssertNil(answer.refusal)
        XCTAssertEqual(answer.rows.map(\.dayRate), [200])
    }
}
