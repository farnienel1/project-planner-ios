import XCTest
@testable import Project_Planner

/// Point 168 of the owner's list: a booking is moved to another job from Daily Overview's Edit booking. Before, the phone
/// could only delete it and book again.
@MainActor
final class Point168MoveBookingTests: XCTestCase {
    /// Main-actor stores must not be released inside this test host.
    private static var retained: [AnyObject] = []

    nonisolated override func setUp() {
        super.setUp()
        JobAccessContext.updateViewer(nil)
    }

    private func monday() throws -> Date {
        try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: "2026-11-02"))
    }

    private func job(smallWorks: Bool = false) -> Project {
        var job = Project(
            jobNumber: "TEST-2", siteName: "TEST-Site", addressLine1: "", townCity: "", postcode: "",
            client: Client(name: "TEST-Client"), startDate: Date(), endDate: Date(),
            jobType: smallWorks ? .smallWorks : .catA, manager: .na, managerIds: []
        )
        job.sourceCollection = smallWorks ? .smallWorks : .projects
        return job
    }

    func testOnlyTheJobOfALabourBookingChanges() throws {
        let stored = LogicFixtures.booking(on: try monday(), slot: .customHours, start: "08:00", end: "12:00", breakRemoved: true)
        let target = job()
        let moved = BookingJobMove.moved(stored, to: target)
        XCTAssertEqual(BookingWritePatch.changedLabourFields(from: stored, to: moved), ["projectId"])
        XCTAssertEqual(moved.storedProjectId, target.documentId)
        XCTAssertEqual(moved.id, stored.id, "the same booking, never a new one")
        XCTAssertEqual(BookingJobMove.moved(moved, to: target), moved, "the job it is on already is no move")
    }

    func testAManagerBookingMovesFromAPlaceOrAJobToAJob() throws {
        let yard = ManagerSiteBooking(
            userId: "TEST-manager", date: try monday(), timeSlot: .fullDay, locationType: .custom, customLocationName: "TEST-Yard"
        )
        let small = job(smallWorks: true)
        let moved = BookingJobMove.moved(yard, to: small)
        XCTAssertEqual(moved.locationType, .smallWork)
        XCTAssertEqual(moved.storedLocationId, small.documentId)
        XCTAssertNil(moved.customLocationName)
        XCTAssertEqual(
            BookingWritePatch.changedManagerFields(from: yard, to: moved), ["locationType", "locationId", "customLocationName"]
        )
        let project = job()
        let again = BookingJobMove.moved(moved, to: project)
        XCTAssertEqual(again.locationType, .project)
        XCTAssertEqual(again.storedLocationId, project.documentId)
    }

    /// The rulebook writes the job and its collection together, and drops the name of a custom place.
    func testWhatTheRulebookWritesForAMove() throws {
        let labour = try XCTUnwrap(CanonicalBusinessEngine.bookingUpdateWrite(
            before: ["operativeId": "TEST-u", "projectId": "A", "jobCollection": "projects", "timeSlot": "Full Day"],
            next: ["projectId": "B", "jobCollection": "smallWorks"]
        ))
        XCTAssertEqual(Set(labour.setKeys), ["projectId", "jobCollection"])
        XCTAssertTrue(labour.removeKeys.isEmpty)
        let manager = try XCTUnwrap(CanonicalBusinessEngine.managerSiteBookingUpdateWriteFields(
            before: ["userId": "TEST-u", "locationType": "custom", "customLocationName": "TEST-Yard"],
            next: [
                "userId": "TEST-u", "locationType": "project", "locationId": "B", "jobCollection": "projects",
                "customLocationName": NSNull()
            ]
        ))
        XCTAssertEqual(Set(manager.setKeys), ["locationType", "locationId", "jobCollection"])
        XCTAssertEqual(manager.removeKeys, ["customLocationName"])
    }

    /// With no signal the move is refused with the usual sentence; other edits still wait for the signal.
    func testAMoveNeedsASignal() {
        XCTAssertEqual(OfflinePolicy.availability(UnlistedOfflineAction.moveBookingToJob), .onlineOnly)
        XCTAssertFalse(OfflinePolicy.isEnabled(UnlistedOfflineAction.moveBookingToJob, isOnline: false))
        XCTAssertTrue(OfflinePolicy.isEnabled(UnlistedOfflineAction.moveBookingToJob, isOnline: true))
        XCTAssertEqual(OfflinePolicy.onlineOnlyMessage, "Connect to the internet to change this")
    }

    /// The move is one edit of the stored booking (its job fields only), not a new booking and a delete.
    func testAManagerBookingMoveIsOneEdit() async throws {
        let backend = FirebaseBackend()
        let store = ManagerScheduleStore()
        Self.retained += [backend, store]
        store.setFirebaseBackend(backend)
        var stored = ManagerSiteBooking(userId: "TEST-manager", date: try monday(), timeSlot: .fullDay, locationType: .office)
        // As the website writes it: the id in small letters.
        stored.documentId = stored.id.uuidString.lowercased()
        store.managerSiteBookings = [stored]
        var written: [Set<String>] = []
        var documents: [String] = []
        var onPhone: [UUID] = []
        // Looked at while the change is sent: once it is accepted the store reads the bookings again, and nobody is signed
        // in here.
        store.saveWriteTestSeam = { [unowned store] booking, changedFields in
            written.append(changedFields ?? ["a new booking"])
            documents.append(booking.documentKey)
            onPhone = store.managerSiteBookings.map(\.id)
        }
        let organizationId = backend.resolvedOrganizationIdForOfflineWrites() ?? "TEST-org"
        let result = await store.saveBookingReportingProblem(
            BookingJobMove.moved(stored, to: job()), organizationId: organizationId
        )
        XCTAssertEqual(result, .saved)
        XCTAssertEqual(written.count, 1)
        XCTAssertEqual(written.first, ["locationType", "locationId"])
        XCTAssertEqual(documents, [stored.id.uuidString.lowercased()], "the stored booking itself, in its own letters")
        XCTAssertEqual(onPhone, [stored.id], "one booking on the schedule, not two")
    }

    func testBothKindsOfBookingOnDailyOverviewOfferTheMove() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let screen = try String(
            contentsOf: root.appendingPathComponent("Project Planner/Views/DailyOverviewView.swift"), encoding: .utf8
        )
        XCTAssertEqual(screen.components(separatedBy: ".withJobMove(jobMoveCard(").count - 1, 2)
        XCTAssertEqual(screen.components(separatedBy: "BookingJobMove.moved(updated, to: moveJob)").count - 1, 2)
        XCTAssertEqual(screen.components(separatedBy: "|| moveJob != nil\n").count - 1, 2)
    }
}
