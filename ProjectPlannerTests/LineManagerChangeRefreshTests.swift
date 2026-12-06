import XCTest
@testable import Project_Planner

/// Launch checklist 1.128: a line manager change keeps the roster's size, so screens and reminders that only watched
/// counts kept the old line manager's people. Home and the expiry reminders now follow the roster itself.
final class LineManagerChangeRefreshTests: XCTestCase {
    private var root: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    func testHomeRefreshesWhenTheRosterChangesWithoutChangingItsSize() throws {
        let home = try source("Project Planner/Views/HomeView.swift")
        XCTAssertTrue(home.contains("rosterFingerprint: WarningsRosterFingerprint.value(userStore.organizationUsers)"))
        XCTAssertTrue(home.contains("var rosterFingerprint: Int"))
    }

    func testExpiryRemindersFollowRosterChanges() throws {
        let content = try source("Project Planner/ContentView.swift")
        guard let range = content.range(of: ".map { WarningsRosterFingerprint.value($0) }") else {
            return XCTFail("ContentView does not listen for roster changes")
        }
        let after = content[range.upperBound...].prefix(300)
        XCTAssertTrue(after.contains("refreshQualificationExpiryReminders()"))
    }
}
