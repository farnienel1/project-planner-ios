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

    private func titles(_ store: DLStore) -> [String] {
        store.groups().flatMap(\.items).map(\.title)
    }

    func testLocationMatchesAnyOfSeveralFloors() {
        let store = DLStore(items: [item("Riser", floors: ["1st Floor", "2nd Floor"]), item("Tiles", floors: ["roof", "2nd floor"])])
        store.now = base
        store.locationFilter = "1st floor"
        XCTAssertEqual(titles(store), ["Riser"])
        store.locationFilter = "2nd Floor"
        XCTAssertEqual(titles(store), ["Riser", "Tiles"])
        XCTAssertEqual(store.locationOptions, ["1st Floor", "2nd Floor", "roof"])
    }

    func testTradeResponsibleAndCriticalNarrow() {
        let store = DLStore(items: [
            item("A", trade: "Electrical", ids: ["ABC"], names: ["Dan"], critical: true),
            item("B", trade: "Plumbing & Gas", ids: ["xyz"], names: ["Sam"]),
        ])
        store.now = base
        XCTAssertEqual(store.responsibleOptions, [DLResponsibleOption(id: "id:abc", name: "Dan"), DLResponsibleOption(id: "id:xyz", name: "Sam")])
        store.tradeFilter = "Electrical"
        XCTAssertEqual(titles(store), ["A"])
        store.clearFilters()
        store.responsibleFilter = "id:abc"
        XCTAssertEqual(titles(store), ["A"], "ids compare without case")
        store.clearFilters()
        store.criticalOnly = true
        XCTAssertEqual(titles(store), ["A"])
        XCTAssertEqual(store.timeline()?.rows.map(\.item.title), ["A"])
    }

    /// Point 122: a person with two entries is listed once and finds the deadlines of both, a space around the search word
    /// changes nothing, and capitals do not come before small letters.
    func testTheFilterReadsAsOnTheWebsite() {
        let saved = RulebookRosterSnapshot.users
        defer { RulebookRosterSnapshot.update(saved) }
        let pat = AppUser(
            id: "TEST-NEW", email: "pat@test.invalid", organizationId: "TEST-org", role: .operative,
            firstName: "Pat", surname: "Test", passwordSet: true, sameEmailUserIds: ["TEST-OLD"]
        )
        RulebookRosterSnapshot.update([pat])
        let store = DLStore(items: [
            item("First", trade: "Zone", floors: ["Zone"], ids: ["TEST-OLD"], names: ["Pat Test"]),
            item("Second", trade: "attic", floors: ["attic"], ids: ["TEST-NEW"], names: ["Pat Test"]),
            item("Third"),
        ])
        store.now = base
        XCTAssertEqual(store.responsibleOptions.map(\.name), ["Pat Test"])
        store.responsibleFilter = store.responsibleOptions.first?.id ?? ""
        XCTAssertEqual(titles(store), ["First", "Second"])
        store.clearFilters()
        store.search = " pat "
        XCTAssertEqual(titles(store), ["First", "Second"])
        store.search = "  "
        XCTAssertFalse(store.isNarrowed)
        XCTAssertEqual(titles(store).count, 3)
        XCTAssertEqual(store.trades, ["All trades", "attic", "Zone"])
        XCTAssertEqual(store.locationOptions, ["attic", "Zone"])
    }

    /// Point 155: the history says "Moved", as web, with how far.
    func testHistoryOfAMovedDeadline() {
        func line(_ days: Double, reason: String = "Weather") -> String {
            DLChange(at: base, author: "TEST", kind: .rescheduled(from: base, to: base.addingTimeInterval(days * 86_400), reason: reason)).line
        }
        XCTAssertEqual(line(3), "Moved 3 days from 15 Jan → 18 Jan · Weather")
        XCTAssertEqual(line(-1), "Brought forward 1 day from 15 Jan → 14 Jan · Weather")
        XCTAssertEqual(DLChange(at: base, author: "TEST", kind: .rescheduled(from: nil, to: base, reason: "Access")).line, "Moved → 15 Jan · Access")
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

    /// The section with the most urgent deadline first, then by title whatever its capitals (point 122, as web).
    func testSectionOrderByFloor() {
        let store = DLStore(items: [item("A", dayOffset: 40, floors: ["Roof"]), item("B", dayOffset: 41, floors: ["level 2"]),
                                    item("C", dayOffset: 1, floors: ["Risers"]), item("D", dayOffset: 42)])
        store.now = base
        store.grouping = .location
        XCTAssertEqual(store.groups().map(\.title), ["Risers", "level 2", "Roof", "Unassigned area"])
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
