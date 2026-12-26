import XCTest
@testable import Project_Planner

/// Owner report 12 Dec: straight after signing in, iPhone Projects showed 6 of 9 projects (none active) and Small works
/// 2 of 5, until the app was closed. The saved job copy was read under a key without the person or the organisation
/// (`<user>_projects` or the global `projects` blob), and the in-memory job list survived sign-out. AGENTS.md
/// rule 2: organisation data is read only from the open organisation's copy, and sign-out empties the stores.
final class OrganizationScopedCacheTests: XCTestCase {
    func testKeyAlwaysNamesTheOrganisation() {
        XCTAssertEqual(
            PersistenceService.organizationScopedKey("projects", userId: "u1", organizationId: "ORG-A"),
            "u1_org-a_projects"
        )
        // A store with no person set (bookings) keeps its company copy; it is still that company's only.
        XCTAssertEqual(PersistenceService.organizationScopedKey("bookings", userId: nil, organizationId: "org-a"), "org-a_bookings")
        XCTAssertEqual(PersistenceService.organizationScopedKey("bookings", userId: "  ", organizationId: "org-a"), "org-a_bookings")
        // Jobs and clients need the person: an old build wrote `<org>_projects` while nobody was set.
        XCTAssertNil(PersistenceService.organizationScopedKey("projects", userId: nil, organizationId: "org-a", requiresPerson: true))
        XCTAssertEqual(
            PersistenceService.organizationScopedKey("projects", userId: "a@b.com", organizationId: "org-a", requiresPerson: true),
            "a@b.com_org-a_projects"
        )
        XCTAssertNil(PersistenceService.organizationScopedKey("projects", userId: "u1", organizationId: nil))
        XCTAssertNil(PersistenceService.organizationScopedKey("projects", userId: nil, organizationId: nil))
        XCTAssertNil(PersistenceService.organizationScopedKey("projects", userId: "u1", organizationId: ""))
    }

    func testDifferentOrganisationsNeverShareAKey() {
        XCTAssertNotEqual(
            PersistenceService.organizationScopedKey("bookings", userId: "u1", organizationId: "org-a"),
            PersistenceService.organizationScopedKey("bookings", userId: "u1", organizationId: "org-b")
        )
    }

    func testOrganisationDataHasNoUnscopedFallback() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Project Planner/Core/PersistenceService.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(source.contains("legacyProjectsKey"), "no fallback to the global projects blob")
        for function in ["saveProjectData", "loadProjectData", "saveOperativeData", "loadOperativeData", "saveBookingData", "loadBookingData"] {
            guard let start = source.range(of: "func \(function)(") else { return XCTFail("missing \(function)") }
            let body = source[start.upperBound...].prefix(400)
            XCTAssertTrue(body.contains("organizationKey("), "\(function) uses the organisation key")
            XCTAssertFalse(body.contains("getUserSpecificKey("), "\(function) never uses the unscoped key")
        }
    }

    func testSignOutEmptiesTheJobStoreInsteadOfReloading() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Project Planner/Core/ProjectStore.swift"),
            encoding: .utf8
        )
        guard let start = source.range(of: "forName: .userDidSignOut") else { return XCTFail("no sign-out observer") }
        let body = source[start.upperBound...].prefix(900)
        XCTAssertTrue(body.contains("discardInMemoryForOrganizationSwitch()"), "sign-out empties the job list")
        XCTAssertFalse(body.contains("self?.setCurrentUser(nil)"), "sign-out does not reload jobs from disk")
    }

    func testSignOutClearsTheViewerAndEveryOrganisationStore() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Project Planner/ProjectPlannerRootView.swift"),
            encoding: .utf8
        )
        guard let start = source.range(of: "publisher(for: .userDidSignOut)") else { return XCTFail("no sign-out handler") }
        let body = source[start.upperBound...].prefix(1600)
        for call in [
            "projectStore.discardInMemoryForOrganizationSwitch()",
            "bookingStore.discardInMemoryForOrganizationSwitch()",
            "managerScheduleStore.discardInMemoryForOrganizationSwitch()",
            "taskStore.discardInMemoryForOrganizationSwitch()",
            "JobAccessContext.resetForOrganizationSwitch()",
            "JobAccessContext.updateViewer(nil)",
        ] {
            XCTAssertTrue(body.contains(call), "sign-out runs \(call)")
        }
    }

    /// The warnings and the sub contractors (firms and their bookings) go with the person too.
    @MainActor
    func testSignOutEmptiesTheWarningsAndTheSubcontractors() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Project Planner/ProjectPlannerRootView.swift"),
            encoding: .utf8
        )
        let start = try XCTUnwrap(source.range(of: "publisher(for: .userDidSignOut)"))
        let body = source[start.upperBound...].prefix(2600)
        XCTAssertTrue(body.contains("subcontractorStore.discardInMemoryForOrganizationSwitch()"))
        XCTAssertTrue(body.contains("WarningsService.shared.clearOnSignOut()"))

        let store = SubcontractorStore()
        store.subcontractors = [Subcontractor(name: "Test firm", subcontractorType: "Roofer")]
        store.bookings = [SubcontractorBooking(subcontractorId: UUID(), projectId: UUID(), date: Date(), timeSlot: .fullDay, bookedBy: "test")]
        store.isLoading = true
        store.discardInMemoryForOrganizationSwitch()
        XCTAssertTrue(store.subcontractors.isEmpty)
        XCTAssertTrue(store.bookings.isEmpty)
        XCTAssertFalse(store.isLoading)

        // A load that was still running never puts them back.
        let loader = try String(contentsOf: root.appendingPathComponent("Project Planner/Core/SubcontractorStore.swift"), encoding: .utf8)
        XCTAssertEqual(loader.components(separatedBy: "guard epoch == discardEpoch else { return }").count - 1, 3)
    }

    func testProjectDataNeedsThePerson() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Project Planner/Core/PersistenceService.swift"),
            encoding: .utf8
        )
        for function in ["saveProjectData", "loadProjectData"] {
            guard let start = source.range(of: "func \(function)(") else { return XCTFail("missing \(function)") }
            XCTAssertTrue(source[start.upperBound...].prefix(400).contains("requiresPerson: true"), "\(function) needs the person")
        }
    }
}
