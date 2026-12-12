import XCTest
@testable import Project_Planner

/// Owner report 12 Dec: straight after signing in, iPhone Projects showed 6 of 9 projects (none active) and Small works
/// 2 of 5, until the app was closed. The saved job copy was read under a key without the person or the organisation
/// (`<org>_projects`, `<user>_projects` or the global `projects` blob). AGENTS.md rule 2: organisation data is read
/// only from this person's copy for the open organisation.
final class OrganizationScopedCacheTests: XCTestCase {
    func testKeyNeedsBothPersonAndOrganisation() {
        XCTAssertEqual(
            PersistenceService.organizationScopedKey("projects", userId: "u1", organizationId: "ORG-A"),
            "u1_org-a_projects"
        )
        XCTAssertNil(PersistenceService.organizationScopedKey("projects", userId: nil, organizationId: "org-a"))
        XCTAssertNil(PersistenceService.organizationScopedKey("projects", userId: "  ", organizationId: "org-a"))
        XCTAssertNil(PersistenceService.organizationScopedKey("projects", userId: "u1", organizationId: nil))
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
            XCTAssertTrue(body.contains("organizationKey("), "\(function) uses the person + organisation key")
            XCTAssertFalse(body.contains("getUserSpecificKey("), "\(function) never uses the unscoped key")
        }
    }
}
