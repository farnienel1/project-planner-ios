import XCTest
@testable import Project_Planner

/// Point 100 of the owner's list: Quick Add on a job's week goes in quarter hours, as Book labour (RULEBOOK §37).
@MainActor
final class Point100QuickAddQuarterHourTests: XCTestCase {
    func testQuarterPastSevenCanBeChosen() {
        let starts = BookLabourClockWheels.offered(in: BookLabourClockWheels.startRange(end: 16 * 60))
        XCTAssertTrue(starts.contains(7 * 60 + 15))
        XCTAssertEqual(starts.last, 15 * 60 + 45)
        let ends = BookLabourClockWheels.offered(in: BookLabourClockWheels.endRange(start: 7 * 60 + 15, end: 16 * 60))
        XCTAssertEqual(ends.first, 7 * 60 + 30)
        XCTAssertEqual(ends.last, 23 * 60 + 45)
    }

    /// The sheet's menus read their times from there only.
    func testTheQuickAddMenusUseTheSharedTimes() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let sheet = try String(
            contentsOf: root.appendingPathComponent("Project Planner/Views/ScheduleQuickAddSheet.swift"), encoding: .utf8
        )
        XCTAssertTrue(sheet.contains("BookLabourClockWheels.startRange(end: customEnd)"))
        XCTAssertTrue(sheet.contains("BookLabourClockWheels.endRange(start: customStart, end: customEnd)"))
        XCTAssertFalse(sheet.contains("by: 30"))
    }
}
