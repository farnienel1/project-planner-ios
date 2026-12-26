import XCTest
@testable import Project_Planner

/// Schedule booking: everyone who can be ticked is saved, or the screen says why. The people list
/// (`ScheduleBookablePersonBuilder.build`) also holds a manager or admin with no active Operatives row; the save built
/// its people from the labour rows only, so they were left out: alone "Nothing new to save", with others "Booking
/// Confirmed". The website books them in `managerSiteBookings` (`ScheduleOperativeForm.tsx`, RULEBOOK 1.127.0 §21
/// `scheduleQuickAddTarget`).
@MainActor
final class ScheduleBookingManagerSaveTests: XCTestCase {
    private let org = "TEST-ORG"
    private let jobId = UUID()

    nonisolated override func setUp() {
        super.setUp()
        JobAccessContext.updateViewer(nil)
    }

    nonisolated override func tearDown() {
        JobAccessContext.updateViewer(nil)
        super.tearDown()
    }

    private func account(_ id: String, role: UserRole, permissions: UserPermissions) -> AppUser {
        AppUser(
            id: id,
            email: "\(id)@x.test".lowercased(),
            organizationId: org,
            role: role,
            firstName: "TEST-\(id)",
            surname: "Person",
            isActive: true,
            passwordSet: true,
            permissions: permissions
        )
    }

    private func manager(_ id: String) -> AppUser { account(id, role: .manager, permissions: UserPermissions(manager: true)) }

    private func row(for user: AppUser, isActive: Bool) -> Operative {
        Operative(
            id: UUID(), firstName: user.firstName, lastName: user.surname, email: user.email,
            startDate: Date(timeIntervalSince1970: 0), isActive: isActive
        )
    }

    private struct Saved {
        let people: [ScheduleBookablePerson]
        let labour: [Operative]
        let routes: [ScheduleBookingSavePerson]

        func person(_ user: AppUser) -> ScheduleBookablePerson? { people.first { $0.userId == user.id } }
        func target(_ user: AppUser) -> ScheduleBookingSavePerson.Target? {
            person(user).flatMap { person in routes.first { $0.listId == person.operativeId }?.target }
        }
    }

    /// The calls `proceedWithBooking` makes with everyone on the people list ticked.
    private func saved(
        users: [AppUser], operatives: [Operative], smallWorks: Bool = false, operativesLoaded: Bool = true
    ) -> Saved {
        let people = ScheduleBookablePersonBuilder.build(operatives: operatives, users: users, projectId: jobId, bookings: [])
        let labour = ScheduleBookablePersonBuilder.labourRows(operatives: operatives, users: users)
        return Saved(people: people, labour: labour, routes: ScheduleBookingSavePeople.resolve(
            ticked: Set(people.map(\.operativeId)),
            people: people,
            labour: labour,
            smallWorks: smallWorks,
            organizationId: org,
            users: users,
            operatives: operatives,
            operativesLoaded: operativesLoaded
        ))
    }

    /// The defect: on the people list, not among the labour rows the save was built from.
    func testAManagerWithNoOperativesRowIsSavedAsTheWebsiteSavesThem() throws {
        let mgr = manager("mgr-none")
        let admin = account("admin-none", role: .admin, permissions: UserPermissions(adminAccess: true))
        let worker = account("op-1", role: .operative, permissions: UserPermissions(operativeMode: true))
        let result = saved(users: [mgr, admin, worker], operatives: [row(for: worker, isActive: true)])

        for user in [mgr, admin] {
            let person = try XCTUnwrap(result.person(user), "can be ticked")
            XCTAssertFalse(result.labour.contains { $0.id == person.operativeId }, "has no labour row")
            XCTAssertEqual(result.target(user), .manager(userId: user.id, locationType: .project))
        }
        XCTAssertEqual(result.routes.count, 3, "everyone ticked has an outcome")
        XCTAssertEqual(result.routes.filter(\.isLabour).count, 1)
        XCTAssertEqual(
            saved(users: [mgr], operatives: [], smallWorks: true).target(mgr),
            .manager(userId: mgr.id, locationType: .smallWork)
        )
    }

    /// A switched-off Operatives row never counts (website `schedulablePeople`), and the save dropped it the same way.
    func testAManagerWhoseOperativesRowIsInactiveIsNotLeftOut() throws {
        let mgr = manager("mgr-off")
        let worker = account("op-1", role: .operative, permissions: UserPermissions(operativeMode: true))
        let result = saved(users: [mgr, worker], operatives: [row(for: mgr, isActive: false), row(for: worker, isActive: true)])
        XCTAssertNotNil(result.person(mgr), "can be ticked")
        XCTAssertEqual(result.target(mgr), .manager(userId: mgr.id, locationType: .project))
    }

    /// Unchanged: anyone with an active Operatives row, and an operative account with none, is a labour booking.
    func testPeopleWithALabourRowAreFiledAsBefore() throws {
        let mgr = manager("mgr-row")
        let mgrRow = row(for: mgr, isActive: true)
        let worker = account("op-none", role: .operative, permissions: UserPermissions(operativeMode: true))
        let result = saved(users: [mgr, worker], operatives: [mgrRow])
        XCTAssertEqual(result.target(mgr), .labour(operativeId: mgrRow.id))
        XCTAssertEqual(result.target(worker), .labour(operativeId: Booking.internalOperativeId(for: worker.id)))
    }

    /// Nobody is dropped silently: no answer, a list still loading and a person no longer listed are each said.
    func testSomeoneWhoCannotBeSavedIsSaid() throws {
        let mgr = manager("mgr-none")
        let result = saved(users: [mgr], operatives: [], operativesLoaded: false)
        XCTAssertEqual(result.target(mgr), .refused(ScheduleBookingSavePeople.stillLoadingMessage))
        let person = try XCTUnwrap(result.person(mgr))
        XCTAssertEqual(
            ScheduleBookingSavePeople.saveTarget(for: person, answer: nil),
            .refused(ScheduleBookingSavePeople.cannotBeBookedMessage(person.name))
        )
        let gone = UUID()
        XCTAssertEqual(
            ScheduleBookingSavePeople.resolve(ticked: [gone], people: [person], labour: []) { _ in .labour(operativeId: gone) },
            [ScheduleBookingSavePerson(listId: gone, target: .refused(ScheduleBookingSavePeople.noLongerListedMessage))]
        )
        XCTAssertEqual(
            ScheduleBookingSaveOutcome.decide(results: [.saved, .refused("TEST-why")]), .savedWithProblem("TEST-why"),
            "saved with others, the screen no longer says only that the booking is confirmed"
        )
    }

    func testTheManagerBookingCarriesTheJobAndTheHoursPicked() throws {
        let day = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-07"))
        let choice = OperativeDayBookingChoice(
            timeSlot: .customHours, workStartTime: "08:00", workEndTime: "12:00", isBreakRemoved: true, otMultiplierOverride: 2
        )
        let booking = ScheduleManagerBookingEntry.booking(
            userId: "mgr-none", locationType: .project, jobId: jobId, date: day, choice: choice
        )
        XCTAssertEqual(booking.userId, "mgr-none")
        XCTAssertEqual(booking.locationType, .project)
        XCTAssertEqual(booking.locationId, jobId)
        XCTAssertEqual(OrganizationRulebookContext.dayKey(booking.date), "2026-11-07")
        XCTAssertEqual(booking.timeSlot, .customHours)
        XCTAssertEqual(booking.workStartTime, "08:00")
        XCTAssertEqual(booking.workEndTime, "12:00")
        XCTAssertTrue(booking.isBreakRemoved)
        XCTAssertEqual(booking.otMultiplierOverride, 2)
        XCTAssertNil(booking.bookingGroupId)

        // Already saved: only the same request at the same rate (website `isExactDuplicateManagerBooking`).
        XCTAssertTrue(ScheduleManagerBookingEntry.isAlreadySaved(booking, in: [booking]))
        var other = booking
        other.otMultiplierOverride = 1.5
        XCTAssertFalse(ScheduleManagerBookingEntry.isAlreadySaved(booking, in: [other]))
        other = booking
        other.workEndTime = "13:00"
        XCTAssertFalse(ScheduleManagerBookingEntry.isAlreadySaved(booking, in: [other]))
        other = booking
        other.locationId = UUID()
        XCTAssertFalse(ScheduleManagerBookingEntry.isAlreadySaved(booking, in: [other]))
    }

    /// Every manager booking ends in an outcome, Replace included.
    func testEveryManagerBookingReportsItsOutcome() async throws {
        let store = ManagerScheduleStore() // no server: each save is refused, never forgotten
        let days = try ["2026-11-02", "2026-11-03"].map { try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: $0)) }
        let entries = days.enumerated().map { index, day in
            ScheduleManagerBookingEntry(
                booking: ScheduleManagerBookingEntry.booking(
                    userId: "mgr-none", locationType: .project, jobId: jobId, date: day,
                    choice: OperativeDayBookingChoice(timeSlot: .fullDay)
                ),
                refs: index == 0 ? [] : [RulebookBookingReplaceRef(collection: "bookings", bookingId: "TEST-gone")]
            )
        }
        let results = await store.saveScheduleBookings(
            entries, labourBookings: [], organizationId: nil, session: BookingWriteSession(organizationId: nil)
        )
        XCTAssertEqual(results, [
            .refused("This booking could not be saved."), .refused(BookingReplaceMessages.notOnThisPhone),
        ])
    }

    /// The screen itself: the save goes through these functions, with the shared outcome. A
    /// manager booking sends no "You've Been Booked" from here: the store tells them (1.188.0); labour bookings keep it.
    /// RULEBOOK §21 `bookableJobs`: "Edit group" on an inactive job changes the bookings of the people in the group; a
    /// person added to it would be a new booking and is refused, as on the page itself.
    func testAnInactiveJobTakesNobodyNewInAGroup() throws {
        let inGroup = ScheduleBookingSavePerson(listId: UUID(), target: .labour(operativeId: UUID()))
        let added = ScheduleBookingSavePerson(listId: UUID(), target: .labour(operativeId: UUID()))
        let addedManager = ScheduleBookingSavePerson(listId: UUID(), target: .manager(userId: "TEST-m", locationType: .project))
        let unknown = ScheduleBookingSavePerson(listId: UUID(), target: .refused("TEST-why"))
        let everyone = [inGroup, added, addedManager, unknown]
        func saved(live: Bool) -> [ScheduleBookingSavePerson] {
            ScheduleBookingSavePeople.stopNewPeople(everyone, alreadyBooked: [inGroup.listId], jobTakesNewBookings: live)
        }
        XCTAssertEqual(saved(live: true), everyone)
        XCTAssertEqual(saved(live: false).map(\.listId), everyone.map(\.listId), "everybody is answered for")
        XCTAssertEqual(saved(live: false).map(\.target), [
            inGroup.target,
            .refused(ScheduleBookingSavePeople.jobNotBookableMessage),
            .refused(ScheduleBookingSavePeople.jobNotBookableMessage),
            .refused("TEST-why"),
        ])
        let view = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Project Planner/Views/ScheduleOperativeView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(view.contains("let savePeople = ScheduleBookingSavePeople.stopNewPeople("))
    }

    /// The same for an extra day of somebody already in the group: that day is refused, and the days already booked,
    /// which the screen handles first as edits, are saved.
    func testAnInactiveJobTakesNoExtraDayInAGroup() throws {
        XCTAssertNil(ScheduleBookingSavePeople.newDayRefusal(jobTakesNewBookings: true))
        let refusal = try XCTUnwrap(ScheduleBookingSavePeople.newDayRefusal(jobTakesNewBookings: false))
        XCTAssertEqual(refusal, .refused(ScheduleBookingSavePeople.jobNotBookableMessage))
        XCTAssertEqual(
            ScheduleBookingSaveOutcome.decide(results: [.saved, refusal]),
            .savedWithProblem(ScheduleBookingSavePeople.jobNotBookableMessage),
            "the changed day is saved and the extra day is said"
        )
        let view = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Project Planner/Views/ScheduleOperativeView.swift"),
            encoding: .utf8
        )
        let edit = try XCTUnwrap(view.range(of: "let result = await bookingStore.updateBookingReportingProblem("))
        let newDays = view[edit.upperBound...]
        let parts = newDays.components(separatedBy: "saveResults.append(newDayRefusal)")
        XCTAssertEqual(parts.count, 3, "one stop for a manager's day and one for a labour day, both after the edits")
        XCTAssertFalse(parts[0].contains("managerBookings.append("))
        XCTAssertTrue(parts.count == 3 && parts[1].contains("managerBookings.append("))
        XCTAssertFalse(parts.count == 3 && parts[1].contains("var booking = Booking("))
        XCTAssertTrue(parts.count == 3 && parts[2].contains("var booking = Booking("))
        XCTAssertTrue(view.contains(
            "let newDayRefusal = ScheduleBookingSavePeople.newDayRefusal(jobTakesNewBookings: jobTakesNewBookings)"
        ))
    }

    /// Edit group open while one of its bookings is deleted on another device, and the row has already left this phone's
    /// list: that day is refused in the words of any edited booking that is gone, and is never made again. The other day
    /// is saved, and a day that never had a booking still makes one.
    func testABookingOfTheGroupDeletedElsewhereIsNeverMadeAgain() async throws {
        let outbox = OfflineOutboxStore.shared
        outbox.clearAll()
        defer { outbox.clearAll() }
        let gone = LogicFixtures.booking(on: Date(), slot: .customHours, start: "07:30", end: "16:00")
        let kept = LogicFixtures.booking(
            on: Date().addingTimeInterval(86_400), slot: .customHours, start: "07:30", end: "16:00"
        )
        let opened = [gone.id: gone, kept.id: kept]
        var live = kept
        live.workStartTime = "08:00"
        let store = BookingStore()
        store.bookings = [live]

        XCTAssertNil(ScheduleEditPrefill.bookingToEdit(UUID(), live: store.bookings, opened: opened))
        let keptDay = try XCTUnwrap(ScheduleEditPrefill.bookingToEdit(kept.id, live: store.bookings, opened: opened))
        XCTAssertEqual(keptDay.workStartTime, "08:00", "the copy on this phone, not the older one the form opened with")
        var goneDay = try XCTUnwrap(ScheduleEditPrefill.bookingToEdit(gone.id, live: store.bookings, opened: opened))
        goneDay.workEndTime = "17:00"

        let refused = await store.updateBookingReportingProblem(goneDay, openedAs: opened[gone.id])
        XCTAssertEqual(refused, .refused(BookingStore.editedBookingGoneMessage))
        XCTAssertEqual(store.bookings.map(\.id), [kept.id])
        XCTAssertTrue(outbox.entries.isEmpty, "nothing waits to be sent")
        XCTAssertEqual(
            ScheduleBookingSaveOutcome.decide(results: [.saved, refused]),
            .savedWithProblem(BookingStore.editedBookingGoneMessage)
        )

        let view = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Project Planner/Views/ScheduleOperativeView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(view.contains("let existing = ScheduleEditPrefill.bookingToEdit("))
        XCTAssertFalse(view.contains("let existing = bookingStore.bookings.first(where: { $0.id == rid })"))
        XCTAssertEqual(
            view.components(separatedBy: "replaceBookingOnConfirmByOverrideKey[k] = ").count,
            view.components(separatedBy: "openedBookingsForEdit[b").count,
            "every booking opened for an edit keeps the copy it was opened with"
        )
    }

    /// The deletion has not reached this phone (no signal): the change waits as an edit, never as a new booking, and the
    /// server's refusal of it is final.
    func testAWaitingChangeOfTheGroupIsSentAsAnEdit() async throws {
        let outbox = OfflineOutboxStore.shared
        outbox.clearAll()
        defer { outbox.clearAll() }
        let stored = LogicFixtures.booking(on: Date(), slot: .customHours, start: "07:30", end: "16:00")
        var edited = stored
        edited.workEndTime = "17:00"
        outbox.enqueueSaveBooking(edited, changedFields: ["workEndTime"], organizationId: org, previous: stored)
        let entry = try XCTUnwrap(outbox.entries.first)
        let payload = try JSONDecoder().decode(OfflineSaveBookingPayload.self, from: entry.payload)
        XCTAssertEqual(payload.changedFields, ["workEndTime"])
        XCTAssertTrue(CanonicalBusinessEngine.bookingReplayRefusedIsFinal(errorCode: 5, isCreate: false))
    }

    func testTheScreenSavesEveryoneTicked() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let view = try String(
            contentsOf: root.appendingPathComponent("Project Planner/Views/ScheduleOperativeView.swift"), encoding: .utf8
        )
        let start = try XCTUnwrap(view.range(of: "private func proceedWithBooking()"))
        let end = try XCTUnwrap(view.range(of: "\n    }\n", range: start.upperBound..<view.endIndex))
        let proceed = view[start.lowerBound..<end.lowerBound]
        XCTAssertFalse(proceed.contains("selectableOperatives.filter"), "never only the labour rows")
        XCTAssertTrue(proceed.contains("ScheduleBookingSavePeople.resolve(\n                ticked: selectedOperatives,\n                people: bookablePeople,"))
        XCTAssertTrue(proceed.contains("for person in savePeople {"))
        XCTAssertTrue(proceed.contains("managerScheduleStore.saveScheduleBookings("))
        XCTAssertTrue(proceed.contains("saveResults.append(contentsOf: results)"))
        let managerSave = try XCTUnwrap(proceed.range(of: "if !managerBookings.isEmpty {"))
        let outcome = try XCTUnwrap(proceed.range(of: "let outcome = ", range: managerSave.upperBound..<proceed.endIndex))
        let managerBranch = proceed[managerSave.upperBound..<outcome.lowerBound]
        XCTAssertFalse(managerBranch.contains("createdDatesByOperative[") || managerBranch.contains("createdDatesByOperative."))
        XCTAssertFalse(managerBranch.contains("notifyBookedUsers"))
        XCTAssertTrue(managerBranch.contains("ScheduleChangeNotifier.postBookingStoreDidChange()"), "the grid still refreshes")
        XCTAssertTrue(proceed.contains("let bookedRecipients = createdDatesByOperative.map"), "labour bookings keep their notice")
        XCTAssertTrue(view.contains("return selectedOperatives.reduce(0) { $0 + personPaidHours($1) }"), "the total counts them")
        XCTAssertTrue(view.contains("Operative(\n            id: person.operativeId,"), "✕ and the hours act on the row's person")
    }
}
