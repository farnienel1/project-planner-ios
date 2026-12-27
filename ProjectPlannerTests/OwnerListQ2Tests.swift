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

    /// No company is open here, so the save is refused. The job stands as it was: the next try has the pin to write again,
    /// and the job is still one without a place.
    func testARefusedPinPutsTheJobBackAsItWas() async {
        let store = ProjectStore()
        let stood = job("C510", "TEST-No address", address: "", client: "TEST-Acme")
        let other = job("C511", "TEST-Other", address: "1 High Street", client: "TEST-Acme")
        store.projects = [stood, other]
        var pinned = stood
        pinned.latitude = 53.79
        pinned.longitude = -1.54
        pinned.usesMapPinForLocation = true
        for _ in 1...2 {
            let saved = await store.updateProject(pinned, editedFrom: stood)
            XCTAssertFalse(saved, "Refused the second time too, never \"saved\"")
            XCTAssertEqual(store.projects, [stood, other])
        }
        XCTAssertNil(store.projects.first?.latitude)
    }

    /// The Edit job form closed as saved when the answer was no and no reason stood in the store: a job deleted on another
    /// device while it was open, or no company to save it in.
    func testAnEditThatWasNotSavedSaysWhy() async throws {
        let store = ProjectStore()
        let opened = job("C510", "TEST-Opened", address: "1 High Street", client: "TEST-Acme")
        var renamed = opened
        renamed.siteName = "TEST-Renamed"
        store.projects = []
        let gone = await store.updateProject(renamed, editedFrom: opened)
        XCTAssertFalse(gone)
        XCTAssertNil(store.errorMessage)
        XCTAssertEqual(store.editNotSavedMessage(renamed), RecordDeletedElsewhereError.message)

        store.projects = [opened]
        store.workWriteTestSeam = { _, _ in ProjectStore.companyNotLoadedMessage }
        let refused = await store.updateProject(renamed, editedFrom: opened)
        XCTAssertFalse(refused)
        XCTAssertEqual(store.editNotSavedMessage(renamed), ProjectStore.companyNotLoadedMessage)
        store.errorMessage = "Not saved: TEST-reason"
        XCTAssertEqual(store.editNotSavedMessage(renamed), "Not saved: TEST-reason")

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let form = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/EditProjectView.swift"), encoding: .utf8)
        XCTAssertTrue(form.contains("let saved = await projectStore.updateProject(updatedProject, editedFrom: opened)"))
        XCTAssertTrue(form.contains("if saved {\n                    dismiss()\n                } else {\n                    errorMessage = projectStore.editNotSavedMessage(updatedProject)"))
    }

    /// The saves of one test, answered when the test says so.
    @MainActor
    private final class Saves {
        var asked: [(previous: Project?, answer: CheckedContinuation<String?, Never>)] = []

        func wait(for count: Int) async throws {
            for _ in 0..<400 where asked.count < count { try await Task.sleep(nanoseconds: 5_000_000) }
            guard asked.count >= count else { throw URLError(.timedOut) }
        }
    }

    /// Two edits of one job on their way at once, the second made on top of the first, answered in `order` (0 the first).
    /// Returns what the list shows after each answer, and what each edit was told.
    private func twoEdits(
        order: [Int], refused: Set<Int>
    ) async throws -> (shown: [String], saved: [Bool]) {
        let store = ProjectStore()
        let saves = Saves()
        store.workWriteTestSeam = { _, previous in
            await withCheckedContinuation { saves.asked.append((previous: previous, answer: $0)) }
        }
        let stood = job("C512", "TEST-Two edits", address: "", client: "TEST-Acme")
        var pinned = stood
        pinned.latitude = 53.79
        pinned.longitude = -1.54
        pinned.usesMapPinForLocation = true
        var renamed = pinned
        renamed.siteName = "TEST-Two edits, renamed"
        let first = pinned, second = renamed
        store.projects = [stood]
        let one = Task { await store.updateProject(first, editedFrom: stood) }
        try await saves.wait(for: 1)
        let two = Task { await store.updateProject(second, editedFrom: first) }
        try await saves.wait(for: 2)

        var shown: [String] = []
        for index in order {
            saves.asked[index].answer.resume(returning: refused.contains(index) ? "TEST-Refused" : nil)
            _ = await (index == 0 ? one : two).value
            let row = store.projects.first
            shown.append(row == stood ? "stored" : row == first ? "first" : row == second ? "second" : "other")
        }
        XCTAssertEqual(saves.asked[1].previous, first, "Compared with the copy it was opened on")
        return (shown: shown, saved: [await one.value, await two.value])
    }

    func testTwoEditsOfOneJobBothRefusedPutTheStoredJobBack() async throws {
        let inOrder = try await twoEdits(order: [0, 1], refused: [0, 1])
        XCTAssertEqual(inOrder.shown, ["second", "stored"])
        XCTAssertEqual(inOrder.saved, [false, false])
        let turned = try await twoEdits(order: [1, 0], refused: [0, 1])
        XCTAssertEqual(turned.shown, ["first", "stored"], "The first is still on its way")
    }

    func testTheFirstEditRefusedAndTheSecondStoredShowsTheSecond() async throws {
        let inOrder = try await twoEdits(order: [0, 1], refused: [0])
        XCTAssertEqual(inOrder.shown, ["second", "second"])
        XCTAssertEqual(inOrder.saved, [false, true])
        let turned = try await twoEdits(order: [1, 0], refused: [0])
        XCTAssertEqual(turned.shown, ["second", "second"])
        let secondRefused = try await twoEdits(order: [0, 1], refused: [1])
        XCTAssertEqual(secondRefused.shown, ["second", "first"], "Back to the first, which is stored")
    }

    /// The first edit is still on its way, another phone changes the job, and the second edit was opened before that: only
    /// what the person changed is written, never the older name.
    func testAnEditOpenedBeforeSomebodyElsesChangeIsComparedWithWhatWasOpened() async throws {
        let store = ProjectStore()
        let saves = Saves()
        store.workWriteTestSeam = { _, previous in
            await withCheckedContinuation { saves.asked.append((previous: previous, answer: $0)) }
        }
        let opened = job("C513", "TEST-Old name", address: "", client: "TEST-Acme")
        var pinned = opened
        pinned.latitude = 53.79
        pinned.longitude = -1.54
        pinned.usesMapPinForLocation = true
        var elsewhere = opened
        elsewhere.siteName = "TEST-New name"
        var noted = opened
        noted.notes = "TEST-Note"
        let first = pinned, second = noted
        store.projects = [opened]
        let one = Task { await store.updateProject(first, editedFrom: opened) }
        try await saves.wait(for: 1)
        store.projects = [elsewhere]
        let two = Task { await store.updateProject(second, editedFrom: opened) }
        try await saves.wait(for: 2)
        XCTAssertEqual(saves.asked[1].previous, opened)
        saves.asked[1].answer.resume(returning: "TEST-Refused")
        _ = await two.value
        XCTAssertEqual(store.projects, [first], "The first is still on its way")
        saves.asked[0].answer.resume(returning: "TEST-Refused")
        _ = await one.value
        XCTAssertEqual(store.projects, [elsewhere], "Back to the newest stored copy")
    }

    func testARefusedVisibleToSwitchDoesNotSaySaved() throws {
        XCTAssertTrue(
            try source("Views/ProjectDetailView.swift")
                .contains("let saved = await projectStore.updateProject(project, editedFrom: opened)\n            Feedback.saved(saved)")
        )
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

    /// The edit sheet's chips (`selectSlot` does what `afterPicking` answers).
    func testTheEditSheetPutsTheTypedTimesBackUnderCustom() throws {
        func times(_ start: Int, _ end: Int) -> BookingWheelTimesOnScreen {
            BookingWheelTimesOnScreen(startHour: start, startMinute: 15, endHour: end, endMinute: 45)
        }
        let typed = times(9, 14)
        let morning = times(8, 12)
        let toMorning = BookingWheelTimesOnScreen.afterPicking(.morning, from: .customHours, onScreen: typed, kept: nil, named: morning)
        XCTAssertEqual(toMorning.shown, morning)
        XCTAssertEqual(toMorning.kept, typed)
        let fullDay = times(8, 16)
        let toFullDay = BookingWheelTimesOnScreen.afterPicking(
            .fullDay, from: .morning, onScreen: morning, kept: toMorning.kept, named: fullDay
        )
        XCTAssertEqual(toFullDay.kept, typed, "Another chip keeps them too")
        let back = BookingWheelTimesOnScreen.afterPicking(
            .customHours, from: .fullDay, onScreen: fullDay, kept: toFullDay.kept, named: fullDay
        )
        XCTAssertEqual(back.shown, typed)
        let again = BookingWheelTimesOnScreen.afterPicking(.customHours, from: .customHours, onScreen: typed, kept: nil, named: typed)
        XCTAssertNil(again.shown, "Custom on Custom leaves the wheels alone")
        let neverTyped = BookingWheelTimesOnScreen.afterPicking(.customHours, from: .fullDay, onScreen: fullDay, kept: nil, named: fullDay)
        XCTAssertNil(neverTyped.shown)

        let sheet = try source("Views/BookingHoursEditSheet.swift")
        let start = try XCTUnwrap(sheet.range(of: "private func selectSlot(_ slot: TimeSlot) {"))
        let end = try XCTUnwrap(sheet.range(of: "private func syncSlotWithTimes()", range: start.upperBound..<sheet.endIndex))
        let body = sheet[start.upperBound..<end.lowerBound]
        XCTAssertTrue(body.contains("BookingWheelTimesOnScreen.afterPicking("))
        XCTAssertTrue(body.contains("keptCustomTimes = picked.kept"))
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
        // As the week grid asks: the ids of the row, the account and every Operatives row.
        func answer(_ user: AppUser, _ rows: [Operative]) -> RulebookQuickAddTarget? {
            CanonicalBusinessEngine.scheduleQuickAddTarget(
                personIds: rows.map { Booking.operativeMatchKey(for: $0.id) } + [user.id],
                smallWorks: false, organizationId: org, users: [user], operatives: rows
            )
        }
        func target(_ user: AppUser, _ rows: [Operative]) -> ScheduleQuickAddSave? {
            ScheduleWeekGrid.saveTarget(for: ScheduleWeekGrid.filed(person, by: answer(user, rows)), jobType: .catA)
        }
        var known = manager
        known.storedOrganizationId = org

        // The rulebook names the account; the phone never picks one of the rows itself.
        let loginId = Booking.internalOperativeId(for: manager.id)
        XCTAssertEqual(answer(known, [listed])?.personId, manager.id)
        XCTAssertEqual(target(known, [listed]), .operativeBookings(operativeId: loginId))
        XCTAssertEqual(target(known, [row(for: manager), listed]), .operativeBookings(operativeId: loginId))
        // An account not known to be of this company: the row itself.
        XCTAssertEqual(target(manager, [listed]), .operativeBookings(operativeId: listed.id))

        // Off the list, or not on it: their own diary, as before.
        XCTAssertEqual(answer(known, [row(for: manager, isActive: false)])?.collection, "managerSiteBookings")
        XCTAssertEqual(target(known, []), .managerSiteBookings(userId: manager.id, locationType: .project))
        XCTAssertEqual(ScheduleWeekGrid.filed(person, by: nil), person)
        person.bookable = false
        XCTAssertEqual(ScheduleWeekGrid.filed(person, by: answer(known, [listed])), person)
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

    func testAListNobodyHasReadYetCountsAsLoadingAndEveryFinishedReadEndsIt() throws {
        XCTAssertTrue(DailyOverviewView.stillLoading(false, finishedFor: nil), "Not started")
        XCTAssertTrue(DailyOverviewView.stillLoading(true, finishedFor: org), "Read again")
        // An empty list, a refused read and a phone without a signal all finish for the company.
        XCTAssertFalse(DailyOverviewView.stillLoading(false, finishedFor: org))
        XCTAssertNil(BookingStore().finishedLoadOrganizationId)
        XCTAssertNil(ManagerScheduleStore().finishedLoadOrganizationId)
        XCTAssertTrue(
            try source("Views/DailyOverviewView.swift")
                .contains(".onChange(of: unreadBookingListsOrganizationId, initial: true) { _, _ in startUnreadBookingLists() }")
        )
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

    /// `peopleFilter({ pending: true })`: typed on Active, these three leave everybody in on Pending.
    func testAFilterPendingDoesNotOfferHidesNobodyThere() {
        for type in [OperativesView.FilterType.dayRate, .startDate, .qualifications] {
            XCTAssertFalse(OperativesView.FilterType.filters(type, typed: "150", on: .pending), type.rawValue)
            XCTAssertTrue(OperativesView.FilterType.filters(type, typed: "150", on: .active), type.rawValue)
            XCTAssertTrue(OperativesView.FilterType.filters(type, typed: "150", on: .inactive), type.rawValue)
        }
        XCTAssertTrue(OperativesView.FilterType.filters(.surname, typed: "Per", on: .pending))
        XCTAssertFalse(OperativesView.FilterType.filters(.surname, typed: "", on: .active))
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
