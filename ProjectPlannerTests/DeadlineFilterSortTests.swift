import XCTest
@testable import Project_Planner

/// The Deadlines Filter sheet (Trade, Location, Responsible, Critical path only, Sort): the pure narrowing, and the
/// order `deadlineList` gives (RULEBOOK 1.163.0–1.164.0 §23).
@MainActor
final class DeadlineFilterSortTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func item(_ title: String, dayOffset: Int = 0, trade: String? = nil, floors: [String] = [],
                      ids: [String] = [], names: [String] = [], progress: Double = 0, critical: Bool = false) -> DLDeadline {
        var d = DLDeadline(title: title, due: base.addingTimeInterval(Double(dayOffset) * 86_400))
        d.trade = trade
        d.locations = floors
        d.location = floors.first
        d.assigneeUserIds = ids
        d.assignees = names
        d.progress = progress
        d.isCritical = critical
        return d
    }

    private func onFloor(_ item: DLDeadline, _ floor: String) -> Bool {
        item.floors.contains { $0.caseInsensitiveCompare(floor) == .orderedSame }
    }

    func testLocationMatchesAnyOfSeveralFloors() {
        let multi = item("Riser", floors: ["1st Floor", "2nd Floor"])
        for floor in ["1st Floor", "2nd floor"] {
            XCTAssertTrue(DLFilterSort.matches(multi, trade: "", location: floor, responsibleIds: [],
                                               criticalOnly: false, onFloor: onFloor))
        }
        XCTAssertFalse(DLFilterSort.matches(multi, trade: "", location: "Roof", responsibleIds: [],
                                            criticalOnly: false, onFloor: onFloor))
        XCTAssertEqual(DLFilterSort.locationOptions([multi, item("Roof", floors: ["roof", "2nd floor"])]),
                       ["1st Floor", "2nd Floor", "roof"])
    }

    func testTradeResponsibleAndCriticalNarrow() {
        let a = item("A", trade: "Electrical", ids: ["ABC"], names: ["Dan"], critical: true)
        let b = item("B", trade: "Plumbing & Gas", ids: ["xyz"], names: ["Sam"])
        func pass(_ d: DLDeadline, trade: String = "", ids: Set<String> = [], critical: Bool = false) -> Bool {
            DLFilterSort.matches(d, trade: trade, location: "", responsibleIds: ids, criticalOnly: critical, onFloor: onFloor)
        }
        XCTAssertTrue(pass(a, trade: "Electrical"))
        XCTAssertFalse(pass(b, trade: "Electrical"))
        XCTAssertTrue(pass(a, ids: ["id:abc"]), "ids compare without case")
        XCTAssertFalse(pass(b, ids: ["id:abc"]))
        XCTAssertTrue(pass(a, critical: true))
        XCTAssertFalse(pass(b, critical: true))
        XCTAssertEqual(DLFilterSort.responsibleOptions([b, a, a]).map(\.name), ["Dan", "Sam"])
    }

    func testSortOrders() {
        let early = item("Early", dayOffset: 0, trade: "Plumbing & Gas", names: ["Zoe"], progress: 0.8)
        let mid = item("Mid", dayOffset: 1, trade: nil, names: [], progress: 0.1, critical: true)
        let late = item("Late", dayOffset: 2, trade: "Electrical", names: ["Amy"], progress: 0.1)
        let store = DLStore(items: [late, early, mid])
        store.now = base
        store.grouping = .location // none has a floor: one section
        func titles(_ sort: DLSort) -> [String] {
            store.sort = sort
            return store.groups().flatMap(\.items).map(\.title)
        }
        XCTAssertEqual(titles(.dueDate), ["Early", "Mid", "Late"])
        XCTAssertEqual(titles(.criticalFirst), ["Mid", "Early", "Late"])
        XCTAssertEqual(titles(.leastProgress), ["Mid", "Late", "Early"])
        XCTAssertEqual(titles(.trade), ["Late", "Early", "Mid"], "no trade last")
        XCTAssertEqual(titles(.responsible), ["Late", "Early", "Mid"], "unassigned last")
    }

    /// Owner 24 Dec: two deadlines due the same day go A to Z by title. Before, the time of day the due date was saved
    /// with decided.
    func testDueTheSameDayGoesByTitle() {
        var zinc = item("Zinc", floors: ["Roof"])
        zinc.due = base.addingTimeInterval(-3_600)
        let store = DLStore(items: [zinc, item("apron", floors: ["Roof"]), item("Boiler", floors: ["Roof"])])
        store.now = base
        XCTAssertEqual(store.groups().map(\.title), ["This week"])
        XCTAssertEqual(store.groups().first?.items.map(\.title), ["apron", "Boiler", "Zinc"])
        XCTAssertTrue(store.summaryLine.contains("Next: apron"), "the heading names the one listed first")
    }

    /// Owner 24 Dec: the timeline says "2 days overdue" or "Met on time", else the due day; a deadline outside the six
    /// weeks is listed with no bar. Before, it always gave the due day and drew such a bar at the edge.
    func testTimelineWordsAndBars() throws {
        var done = item("Done", dayOffset: -20)
        done.status = .complete
        done.completedAt = base.addingTimeInterval(-21 * 86_400)
        var soon = item("Soon", dayOffset: 3)
        soon.start = base.addingTimeInterval(-30 * 86_400)
        let store = DLStore(items: [item("Far", dayOffset: 60), soon, item("Late", dayOffset: -2), done])
        store.now = base
        let timeline = try XCTUnwrap(store.timeline())
        XCTAssertEqual(timeline.rows.map(\.item.title), ["Soon", "Done", "Late", "Far"], "by start, else due day")
        XCTAssertEqual(timeline.rows.map(\.whenText), ["Mon 18 Jan", "Met on time", "2 days overdue", "Tue 16 Mar"])
        XCTAssertEqual(timeline.rows.map { $0.bar?.from }, [0, nil, 5, nil])
        XCTAssertEqual(timeline.rows.map { $0.bar?.days }, [11, nil, 1, nil])
        XCTAssertEqual(timeline.days, 42)
        XCTAssertEqual(timeline.todayFrom, 7, "today's line stays where it was")
        XCTAssertEqual(OrganizationRulebookContext.dayKey(timeline.start), "2027-01-08")
    }

    /// Owner 24 Dec: Completed has Hide / Show, on All by due date only.
    func testOnlyCompletedOnAllByDueDateCanBeHidden() {
        var done = item("Done", dayOffset: -3)
        done.status = .complete
        done.completedAt = base
        let store = DLStore(items: [done, item("Open", dayOffset: 40)])
        store.now = base
        XCTAssertEqual(store.groups().map(\.id), ["later", "completed"])
        XCTAssertEqual(store.groups().map(\.canCollapse), [false, true])
        store.filter = .completed
        XCTAssertEqual(store.groups().map(\.canCollapse), [false])
        store.filter = .all
        store.grouping = .trade
        XCTAssertFalse(store.groups().contains(where: \.canCollapse))
        XCTAssertEqual(CanonicalBusinessEngine.deadlineCollapseLabel(isShown: true), "Hide")
        XCTAssertEqual(CanonicalBusinessEngine.deadlineCollapseLabel(isShown: false), "Show")
    }

    /// The iPhone's order of sections stays: the most urgent deadline first, then by title.
    func testSectionOrderByFloorIsUnchanged() {
        let store = DLStore(items: [item("A", dayOffset: 40, floors: ["Roof"]), item("B", dayOffset: 41, floors: ["level 2"]),
                                    item("C", dayOffset: 1, floors: ["Risers"]), item("D", dayOffset: 42)])
        store.now = base
        store.grouping = .location
        XCTAssertEqual(store.groups().map(\.title), ["Risers", "Roof", "Unassigned area", "level 2"])
    }

    func testStoreFilterCountAndClear() {
        let store = DLStore(items: [item("A", trade: "Electrical", floors: ["Roof"], ids: ["u1"], names: ["Dan"])])
        XCTAssertEqual(store.activeFilterCount, 0)
        store.tradeFilter = "Electrical"
        store.locationFilter = "Roof"
        store.responsibleFilter = "id:u1"
        store.criticalOnly = true
        store.sort = .trade
        store.search = "zzz"
        XCTAssertEqual(store.activeFilterCount, 4)
        XCTAssertTrue(store.isNarrowed)
        XCTAssertTrue(store.groups().isEmpty)
        XCTAssertEqual(store.scopedItems.count, 1, "filters never narrow what the counts read")
        store.clearFilters()
        XCTAssertEqual(store.activeFilterCount, 0)
        XCTAssertFalse(store.isNarrowed)
        XCTAssertEqual(store.search, "")
        XCTAssertEqual(store.sort, .trade, "Clear filters leaves the sort")
    }
}
