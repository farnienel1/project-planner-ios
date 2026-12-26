import XCTest
@testable import Project_Planner

/// Audit 3 (26 Dec), Warnings and the pages that show "today".
@MainActor
final class Audit3LeaveWarningsTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner").appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: Opening Warnings leaves the scan of a change that just arrived running

    func testHomeOpensWarningsThroughTheHelper() throws {
        let home = try source("Views/HomeView.swift")
        XCTAssertFalse(home.contains("cancelInFlightRefresh"))
        XCTAssertEqual(home.components(separatedBy: "WarningsRefreshHelper.warningsSheetDidOpen()").count - 1, 2)
    }
}
