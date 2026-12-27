import XCTest
@testable import Project_Planner

/// Deleting the last job type of the company's own list is a stored, empty list. It is followed like any other change; it
/// is not read as "could not be loaded", which keeps what is on screen.
@MainActor
final class LastJobTypeDeletedTests: XCTestCase {
    func testAnEmptyStoredListIsFollowed() throws {
        let onScreen: Set<String> = ["CAT A", "Fit out", "On a job"]
        let deleted = try XCTUnwrap(ProjectStore.jobTypesShown(stored: [], onScreen: onScreen, onJobs: ["On a job"]))
        XCTAssertFalse(deleted.contains("Fit out"), "the last own type went on another device")
        XCTAssertTrue(deleted.isSuperset(of: ["CAT A", "On a job"]), "the standard ones and one a job has are always shown")
        let unknown = try XCTUnwrap(ProjectStore.jobTypesShown(stored: nil, onScreen: onScreen, onJobs: []))
        XCTAssertTrue(unknown.contains("Fit out"), "nothing could be read: what is on screen stays")
        XCTAssertEqual(CanonicalBusinessEngine.parseJobTypesDocument(["jobTypes": [String]()]), [])
    }
}
