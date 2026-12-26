import XCTest
@testable import Project_Planner

/// The owner's list of web and iPhone differences: bookings, My Schedule, Daily Overview, people lists, catalogue saves
/// and company settings. One test or more for each point; points 45 and 46 are in `KeptChangesTests`.
@MainActor
final class OwnerListQ2Tests: XCTestCase {
    private let org = "TEST-ORG-Q2"

    override func setUp() async throws {
        OrganizationRulebookContext.update(from: nil)
        JobAccessContext.updateViewer(nil)
    }

    private func account(
        _ id: String, role: UserRole, permissions: UserPermissions = UserPermissions(), superAdmin: Bool = false
    ) -> AppUser {
        AppUser(
            id: id, email: "\(id)@x.test".lowercased(), organizationId: org, role: role,
            firstName: "TEST-\(id)", surname: "Person", isActive: true, passwordSet: true,
            permissions: permissions, isSuperAdmin: superAdmin
        )
    }

    private func row(for user: AppUser, isActive: Bool = true) -> Operative {
        Operative(
            id: UUID(), firstName: user.firstName, lastName: user.surname, email: user.email,
            startDate: Date(timeIntervalSince1970: 0), isActive: isActive
        )
    }

    private func job(_ number: String, _ site: String, address: String, client: String) -> Project {
        Project(
            jobNumber: number, siteName: site, siteAddress: address, client: Client(name: client),
            startDate: Date(timeIntervalSince1970: 0), endDate: Date(timeIntervalSince1970: 0), jobType: .catA, manager: .na
        )
    }

    private func instant(_ text: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: text))
    }

    private func source(_ rel: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner")
        return try String(contentsOf: root.appendingPathComponent(rel), encoding: .utf8)
    }

    // MARK: 42. A wholesaler a colleague deleted

    func testAnEditOfADeletedWholesalerIsRefusedWithWords() throws {
        XCTAssertEqual(RecordWritePlan.action(mode: .update, documentExists: false), .refuseDeletedElsewhere)
        XCTAssertEqual(RecordWritePlan.action(mode: .create, documentExists: false), .create)
        XCTAssertFalse(RecordDeletedElsewhereError.message.isEmpty)
        let backend = try source("FirebaseBackend.swift")
        XCTAssertTrue(backend.contains("RecordWritePlan.action(mode: opened == nil ? .create : .update, documentExists: stored != nil)"))
        XCTAssertTrue(try source("Views/WholesalersRevampViews.swift").contains("RecordDeletedElsewhereError"))
    }

    // MARK: 50. A stored overnight booking

    func testAStoredOvernightBookingIsKeptWhileItsTimesStay() {
        let night = OperativeDayBookingChoice(timeSlot: .customHours, workStartTime: "22:00", workEndTime: "06:00")
        let day = LogicFixtures.day(2026, 12, 9, calendar: LogicFixtures.utc)
        func keeps(_ start: String, _ end: String, opened: OperativeDayBookingChoice?) -> Bool {
            OperativeCustomHoursSheet.keepsStoredOvernight(
                start: start, end: end, policy: .default, referenceDay: day, noteDays: nil, initialChoice: opened
            )
        }
        XCTAssertTrue(keeps("22:00", "06:00", opened: night))
        XCTAssertFalse(keeps("23:00", "06:00", opened: night), "A new overnight time is still refused")
        XCTAssertFalse(keeps("22:00", "06:00", opened: nil), "A new booking has no stored times")
        XCTAssertFalse(keeps("22:00", "06:00", opened: .legacy(.fullDay)))
    }

    // MARK: 51. The pin

    func testAPinIsOnlySavedWhenTheServerHasIt() throws {
        XCTAssertTrue(ProjectStore.reachedTheServer(.success(nil)))
        XCTAssertFalse(ProjectStore.reachedTheServer(.success("Refused")))
        XCTAssertFalse(ProjectStore.reachedTheServer(.failure(URLError(.notConnectedToInternet))))
        XCTAssertTrue(try source("Views/OrgSitesMapView.swift").contains("The pin was not saved. Try again."))
    }

    // MARK: 52. A qualification

    func testAQualificationThatWasNotSavedSaysSoAndLeavesTheList() async throws {
        let store = OperativeStore()
        store.qualifications = [Qualification(id: "TEST-Q1", name: "TEST-First aid")]
        let added = await store.addQualification(Qualification(id: "TEST-Q2", name: "TEST-Scaffold"))
        XCTAssertFalse(added)
        XCTAssertEqual(store.qualifications.map(\.id), ["TEST-Q1"], "It can be tried again")
        let renamed = await store.updateQualification(Qualification(id: "TEST-Q1", name: "TEST-First aid at work"))
        XCTAssertFalse(renamed)
        XCTAssertEqual(store.qualifications.map(\.name), ["TEST-First aid"])
        XCTAssertTrue(try source("Views/QualificationsManagementView.swift").contains("The qualification was not saved. Try again."))
    }

    // MARK: 57. Custom, AM, Custom

    func testCustomOpensOnTheTimesTypedBefore() {
        let custom = OperativeDayBookingChoice(timeSlot: .customHours, workStartTime: "09:15", workEndTime: "14:45")
        let morning = OperativeDayBookingChoice.legacy(.morning)
        XCTAssertEqual(OperativeDayBookingChoice.openedByCustom(morning, kept: custom), custom)
        XCTAssertEqual(OperativeDayBookingChoice.openedByCustom(morning, kept: nil), morning)
        XCTAssertEqual(OperativeDayBookingChoice.openedByCustom(custom, kept: morning), custom)
    }

    // MARK: 59. Leave off on Add User

    func testAPersonInvitedWithLeaveOffGetsNoLeaveFigures() {
        let off = FirebaseBackend.inviteLeaveFields(enabled: false, daysPerYear: 28, startMonth: 1, endMonth: 12, carriesOver: true)
        XCTAssertEqual(Array(off.keys), ["annualLeaveEnabled"])
        XCTAssertEqual(off["annualLeaveEnabled"] as? Bool, false)
        let on = FirebaseBackend.inviteLeaveFields(enabled: true, daysPerYear: 28, startMonth: 1, endMonth: 12, carriesOver: true)
        XCTAssertEqual(on["annualLeaveDaysPerYear"] as? Double, 28)
        XCTAssertEqual(on.count, 5)

        var invited = account("TEST-INVITED", role: .operative, permissions: UserPermissions(operativeMode: true))
        let figures = ["annualLeaveDaysPerYear", "annualLeaveYearStartMonth", "annualLeaveYearEndMonth", "annualLeaveCarriesOver"]
        XCTAssertTrue(figures.allSatisfy { FirebaseBackend.userDocumentPayload(invited)[$0] != nil })
        invited.annualLeaveDefaultsPending = true
        XCTAssertTrue(figures.allSatisfy { FirebaseBackend.userDocumentPayload(invited)[$0] == nil })
    }

    // MARK: 62. Quick Add of a manager on the Operatives list

    func testAManagerOnTheOperativesListIsQuickAddedAsALabourBooking() throws {
        let manager = account("TEST-MGR", role: .manager, permissions: UserPermissions(manager: true))
        let listed = row(for: manager)
        var person = ScheduleWeekPerson(
            id: manager.id, name: "TEST", role: .manager, operativeIds: [listed.id], userIds: [manager.id],
            subcontractorId: nil, savesAsOperativeBooking: false, saveOperativeId: nil, saveUserId: manager.id
        )
        let labour = RulebookQuickAddTarget(collection: "bookings", personId: manager.id, locationType: nil)
        let ownDiary = RulebookQuickAddTarget(collection: "managerSiteBookings", personId: manager.id, locationType: "project")

        let filed = ScheduleWeekGrid.filed(person, by: labour, operatives: [listed])
        XCTAssertEqual(ScheduleWeekGrid.saveTarget(for: filed, jobType: .catA), .operativeBookings(operativeId: listed.id))
        XCTAssertEqual(ScheduleWeekGrid.filed(person, by: ownDiary, operatives: [listed]), person)
        XCTAssertEqual(ScheduleWeekGrid.filed(person, by: nil, operatives: [listed]), person)
        XCTAssertEqual(ScheduleWeekGrid.filed(person, by: labour, operatives: [row(for: manager, isActive: false)]), person)
        person.bookable = false
        XCTAssertEqual(ScheduleWeekGrid.filed(person, by: labour, operatives: [listed]), person)
    }

    // MARK: 79. Reminders by level

    func testRemindersFollowTheLevel() {
        let operative = account("TEST-OP", role: .operative, permissions: UserPermissions(operativeMode: true))
        let manager = account("TEST-MGR", role: .manager, permissions: UserPermissions(manager: true))
        let adminWithOperativeMode = account(
            "TEST-ADM", role: .admin, permissions: UserPermissions(adminAccess: true, operativeMode: true)
        )
        XCTAssertFalse(NotificationService.receivesMaterialCutOffReminder(operative))
        XCTAssertTrue(NotificationService.remindedOfOwnQualifications(operative))
        for user in [manager, adminWithOperativeMode] {
            XCTAssertTrue(NotificationService.receivesMaterialCutOffReminder(user), user.id)
            XCTAssertFalse(NotificationService.remindedOfOwnQualifications(user), user.id)
        }
    }

    // MARK: 86. Unbooked people wait for both booking lists

    func testNobodyIsNamedUnbookedWhileABookingListIsStillEmptyAndLoading() throws {
        func may(_ loading: Bool, _ count: Int, _ managerLoading: Bool, _ managerCount: Int) -> Bool? {
            CanonicalBusinessEngine.dailyOverviewMayPublish(
                bookingsLoading: loading, bookingCount: count, managerLoading: managerLoading, managerBookingCount: managerCount
            )
        }
        XCTAssertEqual(may(true, 0, false, 3), false)
        XCTAssertEqual(may(false, 4, true, 0), false)
        XCTAssertEqual(may(true, 2, true, 3), true)
        XCTAssertEqual(may(false, 0, false, 0), true, "Nobody booked at all: everybody is named")
        let screen = try source("Views/DailyOverviewView.swift")
        XCTAssertTrue(screen.contains("if mayName, !day.unbookedNames.isEmpty"))
        XCTAssertTrue(screen.contains("if mayName, !day.leaveCoverRows.isEmpty"))
    }

    // MARK: 99. The organisation's clock

    func testDatesAndTheCutOffFollowTheCompanysClock() throws {
        // Half past eleven at night UTC on 14 July is half past midnight on the 15th in London, wherever the phone is.
        let night = try instant("2026-07-14T23:30:00Z")
        XCTAssertEqual(DLFormat.stamp(night), "15 Jul, 00:30")
        XCTAssertEqual(DLFormat.day(night), "15 Jul")
        XCTAssertTrue(night.organisationText().contains("15"), night.organisationText())
        let plan = MaterialCutOffReminderPlan.replacement(hour: 16, minute: 0, includeSaturday: false, includeSunday: false)
        XCTAssertFalse(plan.slots.isEmpty)
        XCTAssertTrue(plan.slots.allSatisfy { $0.components.timeZone == OrganizationRulebookContext.timeZone })
    }

    // MARK: 105. "Also off"

    func testSharingOnlyAWeekendIsNotOffTogether() throws {
        func leave(_ userId: String, _ from: String, _ to: String) throws -> HolidayBooking {
            HolidayBooking(
                organizationId: org, userId: userId,
                startDate: try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: from)),
                endDate: try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: to)),
                status: .approved
            )
        }
        // Friday 4 to Sunday 6 December, and Saturday 5 to Monday 7: only the weekend is in both.
        let request = try leave("TEST-SAM", "2026-12-04", "2026-12-06")
        XCTAssertFalse(LeaveAlsoOff.counts(try leave("TEST-ANN", "2026-12-05", "2026-12-07"), beside: request))
        XCTAssertTrue(LeaveAlsoOff.counts(try leave("TEST-BO", "2026-12-04", "2026-12-07"), beside: request))
    }

    // MARK: 116. The filter of Operatives

    func testTheDayRateIsMatchedExactly() {
        XCTAssertTrue(OperativeRateFilter.keeps(dayRate: 150, hourlyRate: nil, typed: "150"))
        XCTAssertFalse(OperativeRateFilter.keeps(dayRate: 1500, hourlyRate: nil, typed: "150"))
        XCTAssertFalse(OperativeRateFilter.keeps(dayRate: 150.25, hourlyRate: nil, typed: "150"))
        XCTAssertTrue(OperativeRateFilter.keeps(dayRate: nil, hourlyRate: 22.5, typed: "22.5"))
        XCTAssertFalse(OperativeRateFilter.keeps(dayRate: nil, hourlyRate: nil, typed: "22.5"))
    }

    func testPendingOffersOnlyTheFiltersThatDoSomethingThere() {
        XCTAssertEqual(OperativesView.FilterType.pendingCases, [.firstName, .surname, .email])
        XCTAssertTrue(OperativesView.FilterType.pickerCases.contains(.dayRate))
    }

    // MARK: 117. Book yourself in

    func testBookYourselfInFindsAJobByAddressAndClient() {
        let dock = job("C100", "Dock House", address: "9 Harbour Lane, Leeds", client: "TEST-Acme")
        let mill = job("C200", "Old Mill", address: "4 River Road, York", client: "TEST-Bright")
        let jobs = [dock, mill]
        func found(_ typed: String) -> [UUID] { SelfBookingJobSearch.jobs(jobs, query: typed).map(\.id) }
        XCTAssertEqual(found("harbour"), [dock.id])
        XCTAssertEqual(found("bright"), [mill.id])
        XCTAssertEqual(found("C100 dock"), [dock.id], "The number and the name typed as one, as before")
        XCTAssertEqual(found("  "), jobs.map(\.id))
        XCTAssertEqual(found("nothing like it"), [])
        XCTAssertEqual(SelfBookingJobSearch.noMatchesText, "No matches")
    }

    // MARK: 121. "On this job"

    func testAManagersOwnBookingCountsAsOnThisJob() {
        let manager = account("TEST-MGR", role: .manager, permissions: UserPermissions(manager: true))
        let other = account("TEST-MGR2", role: .manager, permissions: UserPermissions(manager: true))
        let jobId = UUID()
        func onJob(_ bookings: [ManagerSiteBooking]) -> [String] {
            ScheduleBookablePersonBuilder.build(
                operatives: [], users: [manager, other], projectId: jobId, bookings: [], managerBookings: bookings
            )
            .filter(\.hasPastBookingOnProject).compactMap(\.userId)
        }
        func booking(_ type: ManagerLocationType, _ locationId: UUID?) -> ManagerSiteBooking {
            ManagerSiteBooking(
                userId: manager.id, date: Date(timeIntervalSince1970: 1_796_000_000), timeSlot: .fullDay,
                locationType: type, locationId: locationId
            )
        }
        XCTAssertEqual(onJob([booking(.project, jobId)]), [manager.id])
        XCTAssertEqual(onJob([booking(.project, UUID())]), [])
        XCTAssertEqual(onJob([booking(.office, nil)]), [])
        XCTAssertEqual(onJob([]), [])
    }

    // MARK: 127. The trade and the level labels

    func testTeamLeaveShowsTheTradeOfTheAccount() {
        var fitter = account("TEST-FIT", role: .operative, permissions: UserPermissions(operativeMode: true))
        XCTAssertEqual(AnnualLeavePersonBuilder.tradeLabel(for: fitter, operative: nil), "General")
        fitter.tradeTypePreset = "Electrician"
        XCTAssertEqual(AnnualLeavePersonBuilder.tradeLabel(for: fitter, operative: nil), "Electrician")
        let manager = account("TEST-MGR", role: .manager, permissions: UserPermissions(manager: true))
        XCTAssertEqual(AnnualLeavePersonBuilder.tradeLabel(for: manager, operative: nil), "Management")
    }

    func testAnOperativeHasOneLevelLabel() {
        let both = account("TEST-OP", role: .operative, permissions: UserPermissions(manager: true, operativeMode: true))
        XCTAssertEqual(CanonicalBusinessEngine.personRoleChips(both.permissionSubject), ["Operative"])
        let admin = account("TEST-ADM", role: .admin, permissions: UserPermissions(adminAccess: true, manager: true))
        XCTAssertEqual(CanonicalBusinessEngine.personRoleChips(admin.permissionSubject), ["Manager", "Admin"])
    }

    // MARK: 141. The company address

    func testTheAddressIsOnlyLookedUpWhenItChanged() {
        let stored = Organization(
            firestoreDocumentId: org, name: "TEST-Company", officeAddressLine1: "1 High Street", officeCity: "Leeds",
            officePostcode: "LS1 1AA", countryCode: "GB", defaultLatitude: 53.79, defaultLongitude: -1.54
        )
        func details(line1: String) -> [String: Any] {
            [
                "hasOfficeAddress": true, "officeAddressLine1": line1, "officeAddressLine2": "", "officeCity": "Leeds",
                "officeCounty": "", "officePostcode": "LS1 1AA", "countryCode": "GB",
            ]
        }
        XCTAssertEqual(CanonicalBusinessEngine.companyMapCentreStays(details: details(line1: "1 High Street"), stored: stored), true)
        XCTAssertEqual(CanonicalBusinessEngine.companyMapCentreStays(details: details(line1: "2 High Street"), stored: stored), false)
        XCTAssertEqual(CanonicalBusinessEngine.companyMapCentreStays(details: details(line1: "1 High Street"), stored: nil), false)
    }

    // MARK: 158. The Super Admin

    func testTheSuperAdminIsNamedSo() {
        let owner = account("TEST-OWN", role: .admin, permissions: UserPermissions(adminAccess: true), superAdmin: true)
        let admin = account("TEST-ADM", role: .admin, permissions: UserPermissions(adminAccess: true))
        XCTAssertEqual(ManageUserRowView.adminBadgeLabel(owner), "Super Admin")
        XCTAssertEqual(ManageUserRowView.adminBadgeLabel(admin), "Administrator")
    }

    // MARK: 181. The password at sign-in

    func testThePasswordIsPassedOnAsTyped() throws {
        let screen = try source("AuthenticationView.swift")
        let start = try XCTUnwrap(screen.range(of: "private func signIn() {"))
        let end = try XCTUnwrap(screen.range(of: "\n    }\n", range: start.upperBound..<screen.endIndex))
        let body = screen[start.upperBound..<end.lowerBound]
        XCTAssertTrue(body.contains("password: password\n"))
        XCTAssertFalse(body.contains("password.trimmingCharacters"))
    }
}
