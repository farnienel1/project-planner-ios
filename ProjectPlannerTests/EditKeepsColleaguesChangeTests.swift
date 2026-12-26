import XCTest
@testable import Project_Planner

/// Edit booking saves only what the person changed since the form opened (RULEBOOK §1 "Never re-save what you didn't
/// change"; web `changeBase`). Before, the form was compared with the booking as the phone held it at Save, so a
/// colleague's change that arrived while the form was open was written back to what the form had opened with.
@MainActor
final class EditKeepsColleaguesChangeTests: XCTestCase {
    /// Main-actor stores must not be released inside this test host.
    private static var retained: [AnyObject] = []

    nonisolated override func setUp() {
        super.setUp()
        JobAccessContext.updateViewer(nil)
    }

    nonisolated override func tearDown() {
        JobAccessContext.updateViewer(nil)
        super.tearDown()
    }

    private func monday() throws -> Date {
        try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-02"))
    }

    private func labour() throws -> Booking {
        var booking = LogicFixtures.booking(on: try monday(), slot: .customHours, start: "08:00", end: "12:00")
        booking.operativeKey = "TEST-person"
        booking.notes = "TEST-opened"
        return booking
    }

    private func manager() throws -> ManagerSiteBooking {
        ManagerSiteBooking(
            userId: "TEST-manager", date: try monday(), timeSlot: .customHours, locationType: .project, locationId: UUID(),
            workStartTime: "08:00", workEndTime: "12:00"
        )
    }

    // MARK: Operatives' bookings

    /// A colleague moved the booking to another job and cancelled it while the form was open; the form changed the hours.
    func testTheHoursAreSavedAndTheColleaguesJobAndStatusStay() throws {
        let opened = try labour()
        var live = opened
        live.projectId = UUID()
        live.status = .cancelled
        live.notes = "TEST-colleague"
        var edited = opened
        edited.workEndTime = "14:00"
        let saved = BookingWritePatch.labourEdit(edited, openedAs: opened, over: live)
        XCTAssertEqual(BookingWritePatch.changedLabourFields(from: live, to: saved), ["workEndTime"])
        XCTAssertEqual(saved.projectId, live.projectId)
        XCTAssertEqual(saved.status, .cancelled)
        XCTAssertEqual(saved.notes, "TEST-colleague")
    }

    /// Opened 08:00 to 12:00; this phone does not know yet that a colleague saved 10:00 to 16:00. The finish alone would
    /// make 10:00 to 14:00, which nobody chose: slot, start, finish and break are sent together, and only those.
    func testOneChangedEndSendsTheWholeHours() throws {
        let hours: Set<String> = ["timeSlot", "workStartTime", "workEndTime", "isBreakRemoved"]
        for changed in hours {
            XCTAssertEqual(BookingWritePatch.labourWriteFields([changed]), hours, changed)
            XCTAssertEqual(BookingWritePatch.managerWriteFields([changed, "date"]), hours.union(["date"]), changed)
        }
        XCTAssertEqual(BookingWritePatch.labourWriteFields(["notes", "projectId"]), ["notes", "projectId"])
        XCTAssertEqual(BookingWritePatch.managerWriteFields(["date"]), ["date"])
        XCTAssertTrue(BookingWritePatch.managerWriteFields(["locationType"]).isSuperset(of: ["locationId", "customLocationName"]))

        let opened = try manager()
        var edited = opened
        edited.workEndTime = "14:00"
        let sent = BookingWritePatch.patch(
            BookingWritePatch.managerValues(edited, deletesClearedFields: true),
            fields: BookingWritePatch.managerWriteFields(BookingWritePatch.changedManagerFields(from: opened, to: edited))
        )
        XCTAssertEqual(sent["workStartTime"] as? String, "08:00")
        XCTAssertEqual(sent["workEndTime"] as? String, "14:00")
        XCTAssertNil(sent["date"])

        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("Project Planner/FirebaseBackend.swift"), encoding: .utf8
        )
        XCTAssertTrue(source.contains("var fields = BookingWritePatch.labourWriteFields(changedFields)"))
        XCTAssertTrue(source.contains("fields: BookingWritePatch.managerWriteFields(changedFields).union([\"jobCollection\"])"))
    }

    /// A change kept through a sign-out: a colleague changed the other end meanwhile, so it is not sent over that.
    func testAKeptChangeOfOneEndIsNotSentOverAColleaguesOtherEnd() throws {
        let previous = try manager()
        var edited = previous
        edited.workEndTime = "14:00"
        let payload = OfflineSaveManagerSiteBookingPayload(
            booking: edited, changedFields: ["workEndTime"], previousBooking: previous
        )
        func answer(_ live: ManagerSiteBooking) -> String? {
            OfflineSyncCoordinator.keptManagerDecision(
                payload, live: BookingWritePatch.managerValues(live, deletesClearedFields: false), tombstoned: false
            )
        }
        XCTAssertEqual(answer(previous), "send")
        XCTAssertEqual(answer(edited), "alreadySaved")
        var colleague = previous
        colleague.workStartTime = "10:00"
        XCTAssertEqual(answer(colleague), "refuseChanged")
    }

    /// The same for the place, which is sent as one: a change of the name of the place is not sent over a colleague's move to
    /// a job, and a booking stored without its kind of place or its catalogue is not somebody's change.
    func testAKeptChangeOfThePlaceIsNotSentOverAColleaguesMove() throws {
        var previous = try manager()
        previous.locationType = .custom
        previous.locationId = nil
        previous.customLocationName = "TEST-yard"
        var edited = previous
        edited.customLocationName = "TEST-workshop"
        func answer(_ live: [String: Any], before: ManagerSiteBooking, after: ManagerSiteBooking, _ fields: [String]) -> String? {
            OfflineSyncCoordinator.keptManagerDecision(
                OfflineSaveManagerSiteBookingPayload(booking: after, changedFields: fields, previousBooking: before),
                live: live, tombstoned: false
            )
        }
        func stored(_ booking: ManagerSiteBooking) -> [String: Any] {
            BookingWritePatch.managerValues(booking, deletesClearedFields: false)
        }
        let name = ["customLocationName"]
        XCTAssertEqual(answer(stored(previous), before: previous, after: edited, name), "send")
        XCTAssertEqual(answer(stored(edited), before: previous, after: edited, name), "alreadySaved")
        var colleague = previous
        colleague.locationType = .project
        colleague.locationId = UUID()
        XCTAssertEqual(answer(stored(colleague), before: previous, after: edited, name), "refuseChanged")
        colleague = previous
        colleague.workStartTime = "10:00"
        XCTAssertEqual(answer(stored(colleague), before: previous, after: edited, name), "send", "the hours are not sent")

        let onAJob = try manager()
        var moved = onAJob
        moved.locationId = UUID()
        var old = stored(onAJob)
        old["locationType"] = nil
        old["jobCollection"] = nil
        XCTAssertEqual(answer(old, before: onAJob, after: moved, ["locationId"]), "send", "an older booking, read as on a project")
    }

    /// A colleague changed the hours; this person moved the booking to another job (Daily Overview).
    func testAMoveKeepsTheColleaguesHours() throws {
        let opened = try labour()
        var live = opened
        live.timeSlot = .fullDay
        live.workStartTime = nil
        live.workEndTime = nil
        live.otMultiplierOverride = 2
        var moved = opened
        moved.projectId = Manager.stableId(forFirestoreDocumentId: "TEST-job")
        moved.projectKey = "TEST-job"
        let saved = BookingWritePatch.labourEdit(moved, openedAs: opened, over: live)
        XCTAssertEqual(BookingWritePatch.changedLabourFields(from: live, to: saved), ["projectId"])
        XCTAssertEqual(saved.storedProjectId, "TEST-job")
        XCTAssertEqual(saved.timeSlot, .fullDay)
        XCTAssertEqual(saved.otMultiplierOverride, 2)
    }

    /// The slot, its times and the break are one choice (`BOOKING_SLOT_WRITE_GROUP`): never half of each person's.
    func testTheHoursGoTogether() throws {
        let opened = try labour()
        var live = opened
        live.timeSlot = .fullDay
        live.workStartTime = nil
        live.workEndTime = nil
        live.isBreakRemoved = true
        var edited = opened
        edited.workEndTime = "14:00"
        let saved = BookingWritePatch.labourEdit(edited, openedAs: opened, over: live)
        XCTAssertEqual(saved.timeSlot, .customHours)
        XCTAssertEqual(saved.workStartTime, "08:00")
        XCTAssertEqual(saved.workEndTime, "14:00")
        XCTAssertFalse(saved.isBreakRemoved)
    }

    func testNothingChangedInTheFormChangesNothing() throws {
        let opened = try labour()
        var live = opened
        live.workEndTime = "15:00"
        var pressed = opened
        pressed.updatedAt = Date()
        let saved = BookingWritePatch.labourEdit(pressed, openedAs: opened, over: live)
        XCTAssertEqual(BookingWritePatch.changedLabourFields(from: live, to: saved), [])
    }

    /// The booking is as it was when the form opened: the edit goes on exactly as it is, as before.
    func testNothingArrivedMeanwhileLeavesTheEditAsItIs() throws {
        let opened = try labour()
        var edited = opened
        edited.workEndTime = "14:00"
        edited.updatedAt = Date()
        XCTAssertEqual(BookingWritePatch.labourEdit(edited, openedAs: opened, over: opened), edited)
        let openedManager = try manager()
        var editedManager = openedManager
        editedManager.workEndTime = "14:00"
        XCTAssertEqual(
            BookingWritePatch.managerEdit(editedManager, openedAs: openedManager, over: openedManager), editedManager
        )
    }

    /// The store itself, with a colleague's change on the phone when Save is pressed.
    func testTheStoreKeepsTheColleaguesChange() async throws {
        let opened = try labour()
        var live = opened
        live.notes = "TEST-colleague"
        let store = BookingStore()
        Self.retained.append(store)
        store.bookings = [live]
        var edited = opened
        edited.workEndTime = "14:00"
        _ = await store.updateBooking(edited, openedAs: opened)
        let kept = try XCTUnwrap(store.bookings.first { $0.id == opened.id })
        XCTAssertEqual(kept.notes, "TEST-colleague")
        XCTAssertEqual(kept.workEndTime, "14:00")
    }

    // MARK: Managers' bookings

    func testAManagersPlaceGoesTogetherAndTheHoursStay() throws {
        let opened = try manager()
        var live = opened
        live.locationType = .custom
        live.locationId = nil
        live.customLocationName = "TEST-Yard"
        live.workEndTime = "15:00"
        var moved = opened
        moved.locationId = UUID()
        let saved = BookingWritePatch.managerEdit(moved, openedAs: opened, over: live)
        XCTAssertEqual(saved.locationType, .project)
        XCTAssertEqual(saved.locationId, moved.locationId)
        XCTAssertNil(saved.customLocationName, "never a job with the name of the colleague's place")
        XCTAssertEqual(saved.workEndTime, "15:00")
    }

    func testTheManagerStoreWritesOnlyWhatTheFormChanged() async throws {
        let opened = try manager()
        var live = opened
        live.locationType = .office
        live.locationId = nil
        let backend = FirebaseBackend()
        let store = ManagerScheduleStore()
        Self.retained += [backend, store]
        store.setFirebaseBackend(backend)
        store.managerSiteBookings = [live]
        var written: [Set<String>] = []
        var places: [ManagerLocationType] = []
        store.saveWriteTestSeam = { booking, changedFields in
            written.append(changedFields ?? ["a new booking"])
            places.append(booking.locationType)
        }
        let organizationId = backend.resolvedOrganizationIdForOfflineWrites() ?? "TEST-ORG"
        var edited = opened
        edited.workEndTime = "14:00"
        let result = await store.saveBookingReportingProblem(edited, openedAs: opened, organizationId: organizationId)
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(written, [["workEndTime"]])
        XCTAssertEqual(places, [.office])
    }

    // MARK: Edit project and Edit small work

    /// The form follows the list while it is open; what it saves is compared with the job as it opened. Before, a note a
    /// colleague had saved meanwhile was written back to the old one with any other change.
    func testAnEditedJobKeepsWhatAColleagueChangedMeanwhile() throws {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        var opened = Project(
            jobNumber: "TEST-J-7", siteName: "TEST-Site", addressLine1: "1 Road", townCity: "Leeds", postcode: "LS1 1AA",
            client: Client(name: "TEST-Client"), startDate: start, endDate: start, jobType: .catA, manager: .custom,
            managerIds: []
        )
        opened.description = "TEST-opened"
        var live = opened
        live.description = "TEST-colleague"
        live.isLive = false
        let form = EditProjectSnapshot(
            jobNumber: opened.jobNumber, siteName: "TEST-Renamed", addressLine1: opened.addressLine1, addressLine2: "",
            townCity: opened.townCity, postcode: opened.postcode, startDate: start, endDate: start,
            worksType: opened.customJobType ?? "", description: "TEST-opened", clientId: opened.client.id, managerIds: [],
            locationMode: EditLocationMode.addressFields.rawValue, pinLatitude: nil, pinLongitude: nil
        )
        let edited = EditProjectView.editedJob(
            from: opened, form: form, client: opened.client, jobType: opened.jobType, managers: []
        )
        func written(comparedWith base: Project) throws -> [String] {
            let fields = FirebaseBackend.jobSaveFields(edited, previous: base, organizationId: "TEST-ORG", viewer: nil)
            return try XCTUnwrap(CanonicalBusinessEngine.peopleDocumentWrite(
                "jobWriteFields", before: try XCTUnwrap(fields.previous), next: fields.payload
            )).setKeys
        }
        XCTAssertTrue(try written(comparedWith: opened).contains("siteName"))
        XCTAssertFalse(try written(comparedWith: opened).contains("description"))
        XCTAssertTrue(try written(comparedWith: live).contains("description"), "what the form did before")
        // A job switched to inactive on the website while this phone held it as active stays inactive.
        XCTAssertFalse(try written(comparedWith: opened).contains("isLive"))
    }

    func testTheEditFormSavesAgainstTheJobItOpenedWith() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let form = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/EditProjectView.swift"), encoding: .utf8)
        XCTAssertTrue(form.contains("_openedProject = State(initialValue: project)"))
        XCTAssertTrue(form.contains("let opened = openedProject\n"))
        XCTAssertTrue(form.contains("await projectStore.updateProject(updatedProject, editedFrom: opened)"))
        XCTAssertTrue(form.contains("from: opened,\n                form: form,"))
        XCTAssertFalse(form.contains("editedFrom: project)"))
    }

    // MARK: Every Edit booking hands over the booking it opened with

    func testEveryEditBookingPassesTheOpenedBooking() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let views = [
            ("DailyOverviewView", "(updated, openedAs: booking)", 2),
            ("MyScheduleView", "(updated, openedAs: booking)", 2),
            ("ProjectDetailView", "updated,\n                        openedAs: booking,", 2),
            ("ScheduleOperativeView", "openedAs: openedBookingsForEdit[rid]", 1),
        ]
        for (name, text, count) in views {
            let source = try String(
                contentsOf: root.appendingPathComponent("Project Planner/Views/\(name).swift"), encoding: .utf8
            )
            XCTAssertEqual(source.components(separatedBy: text).count - 1, count, name)
        }
    }
}
