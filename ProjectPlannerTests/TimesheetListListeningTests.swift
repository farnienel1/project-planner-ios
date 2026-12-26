import XCTest
@testable import Project_Planner

/// RULEBOOK §2: Awaiting, Signed off, Exported, their counts and My Timesheets follow what other people do while they are on
/// the screen (web `lib/firebase/liveQueries.test.ts`).
@MainActor
final class TimesheetListListeningTests: XCTestCase {
    func testTheListsListenToTheQueriesTheyLoad() {
        let ids = (1...12).map { "u-\($0)" }
        let queries = TimesheetListQueries.userTimesheets(
            userIds: ids + ["u-1", ""], recentStartDayKeys: ["2026-11-01"], exportedPeople: ["u-1", "u-2"]
        )
        XCTAssertEqual(queries.entries(refused: []), [
            .people(Array(ids.prefix(10))), .people(["u-11", "u-12"]), .payRun("2026-11-01"), .exported,
        ])
        XCTAssertEqual(TimesheetListQueries.none.entries(refused: []), [])
        XCTAssertEqual(
            TimesheetListQueries.mine(ids: ["u-1", "old-1", "u-1"], includeDocumentPrefix: false).entries(refused: []),
            [.person("u-1"), .person("old-1")]
        )
        XCTAssertEqual(
            TimesheetListQueries.mine(ids: ["u-1", "old-1", "old-2"], includeDocumentPrefix: true).entries(refused: []),
            [.person("u-1"), .people(["old-1", "old-2"]), .documents("u-1"), .documents("old-1"), .documents("old-2")]
        )
    }

    /// One id the rules refuse (a login from before, for a line manager) never stops the others from being followed.
    func testARefusedGroupIsFollowedPersonByPerson() {
        let queries = TimesheetListQueries.userTimesheets(
            userIds: ["u-1", "old-1"], recentStartDayKeys: [], exportedPeople: ["u-1", "u-2"]
        )
        let group = TimesheetListQueries.Entry.people(["u-1", "old-1"]).key
        XCTAssertEqual(queries.entries(refused: [group]), [.person("u-1"), .person("old-1"), .exported])
        let old = TimesheetListQueries.Entry.person("old-1").key
        XCTAssertEqual(queries.entries(refused: [group, old]), [.person("u-1"), .exported])
        XCTAssertEqual(
            queries.entries(refused: [group, old, TimesheetListQueries.Entry.exported.key]), [.person("u-1"), .person("u-2")]
        )
    }

    func testChangesThatArriveTogetherLoadOnceAndNeverDuringAnExport() async throws {
        let pace = TimesheetListPace(after: 0.05)
        var loads = 0
        var exporting = false
        pace.held = { exporting }
        pace.reload = { loads += 1 }
        pace.changed()
        pace.changed()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(loads, 1)

        exporting = true
        pace.changed()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(loads, 1)
        exporting = false
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(loads, 2)

        pace.changed()
        pace.stop()
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(loads, 2)
    }
}
