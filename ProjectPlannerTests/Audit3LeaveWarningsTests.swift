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

    // MARK: Midnight and the material order cut-off on an open app

    private func moment(_ dayKey: String, _ hour: Int, _ minute: Int) throws -> Date {
        let midnight = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: dayKey))
        return try XCTUnwrap(OrganizationRulebookContext.calendar.date(byAdding: .minute, value: hour * 60 + minute, to: midnight))
    }

    func testTheClockAsksForAScanAtMidnightAndAtTheCutOff() throws {
        let afternoon = OrganizationClockReading(at: try moment("2026-11-10", 15, 59), cutOffMinutes: 960)
        let cutOff = OrganizationClockReading(at: try moment("2026-11-10", 16, 0), cutOffMinutes: 960)
        let evening = OrganizationClockReading(at: try moment("2026-11-10", 23, 59), cutOffMinutes: 960)
        let nextDay = OrganizationClockReading(at: try moment("2026-11-11", 0, 0), cutOffMinutes: 960)
        XCTAssertFalse(afternoon.cutOffPassed)
        XCTAssertTrue(cutOff.needsWarningScan(after: afternoon))
        XCTAssertFalse(evening.needsWarningScan(after: cutOff))
        XCTAssertEqual(nextDay.dayKey, "2026-11-11")
        XCTAssertTrue(nextDay.needsWarningScan(after: evening))
        // Not known yet (the organisation is loading): no cut-off.
        XCTAssertFalse(OrganizationClockReading(at: try moment("2026-11-10", 18, 0), cutOffMinutes: nil).cutOffPassed)
    }

    func testAPageMovesOnOnlyWhenItWasShowingToday() throws {
        let now = try moment("2026-11-16", 0, 0)
        let shown = { (dayKey: String) throws -> String in
            let day = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: dayKey))
            return OrganizationRulebookContext.dayKey(OrganizationDayWatch.shownDay(day, whenTodayWas: "2026-11-15", now: now))
        }
        XCTAssertEqual(try shown("2026-11-15"), "2026-11-16")
        XCTAssertEqual(try shown("2026-11-20"), "2026-11-20", "a day the person chose stays")
        // Sunday 15 November to Monday 16 November: the week that held today moves on, another week stays.
        let thisWeek = OrganizationDayWatch.shownWeek(try moment("2026-11-11", 9, 0), whenTodayWas: "2026-11-15", now: now)
        XCTAssertEqual(OrganizationRulebookContext.dayKey(thisWeek), "2026-11-16")
        let otherWeek = OrganizationDayWatch.shownWeek(try moment("2026-11-24", 9, 0), whenTodayWas: "2026-11-15", now: now)
        XCTAssertEqual(OrganizationRulebookContext.dayKey(otherWeek), "2026-11-24")
    }

    func testThePagesThatShowTodayListen() throws {
        XCTAssertTrue(try source("ContentView.swift").contains(".modifier(organizationDayWatch)"))
        XCTAssertTrue(try source("Views/HomeView.swift").contains("dayKey: OrganizationRulebookContext.dayKey(Date()),"))
        XCTAssertEqual(try source("Views/DailyOverviewView.swift").components(separatedBy: ".onOrganizationDayChange {").count - 1, 2)
        XCTAssertEqual(try source("Views/MyScheduleView.swift").components(separatedBy: ".onOrganizationDayChange {").count - 1, 2)
        XCTAssertTrue(try source("Views/OrgSitesMapView.swift").contains(".onOrganizationDayChange {"))
    }

    // MARK: An order sent by anybody takes "Material order not placed" away

    func testTheScanListensForOrdersSentToday() throws {
        let helper = try source("Core/WarningsRefreshHelper.swift")
        let reads = try XCTUnwrap(helper.range(of: "let materialLoad = await loadMaterialCutOffInputs("))
        let listens = try XCTUnwrap(helper.range(of: "firebaseBackend.startSentOrdersListener(organizationId:"))
        XCTAssertLessThan(reads.lowerBound, listens.lowerBound)
        let listeners = try source("Core/OrgLiveListeners.swift")
        let start = try XCTUnwrap(listeners.range(of: "func startSentOrdersListener("))
        let body = listeners[start.upperBound...].prefix(900)
        XCTAssertTrue(body.contains("isGreaterThanOrEqualTo: Timestamp(date: startOfToday)"))
        XCTAssertTrue(body.contains("post(name: .liveWarningInputsDidChange"))
    }

    // MARK: The day before the first day (RULEBOOK 1.53.0)

    func testTheScansKeepTheDayBeforeForAnOvernightBooking() throws {
        for (path, day) in [("Core/WarningsRefreshHelper.swift", "coverageStart"), ("Views/WeeklyReportView.swift", "start")] {
            let text = try source(path)
            XCTAssertTrue(text.contains("let bookingsStart = cal.date(byAdding: .day, value: -1, to: \(day)) ?? \(day)"), path)
            XCTAssertEqual(text.components(separatedBy: "return day >= bookingsStart && day <= ").count - 1, 2, path)
        }
    }

    // MARK: Words

    func testTheDayInAClashMessageDoesNotFollowThePhonesLanguage() throws {
        XCTAssertEqual(WarningsComputation.formatDay(try moment("2026-12-29", 9, 0)), "29 Dec 2026")
    }

    func testARefusedDismissalOrApprovalSaysSo() throws {
        let view = try source("Views/WarningsDetailView.swift")
        XCTAssertTrue(view.contains("if !succeeded { refreshMessage = Self.notSavedMessage }"))
        XCTAssertTrue(view.contains("approveWarning(warning, onRefused: { refreshMessage = Self.notSavedMessage })"))
        XCTAssertTrue(try source("Core/WarningResolutionStore.swift").contains("Task { @MainActor in onRefused?() }"))
    }

    // MARK: "Do the days fit" is only asked of figures that have loaded

    func testDaysAreCheckedOnlyAgainstLoadedFigures() throws {
        let view = try source("Views/HolidayView.swift")
        func body(_ start: String) throws -> Substring {
            let from = try XCTUnwrap(view.range(of: start), start)
            let to = try XCTUnwrap(view.range(of: "\n    }\n", range: from.upperBound..<view.endIndex), start)
            return view[from.lowerBound..<to.lowerBound]
        }
        XCTAssertTrue(try body("private var annualLeaveSummary: ").contains("leaveFiguresLoaded(for: u) else { return nil }"))
        XCTAssertTrue(try body("private func allowanceViolationForProposedSelection(").contains("leaveFiguresLoaded(for: u) else { return nil }"), "no warning yet")
        XCTAssertTrue(view.contains("return leaveFiguresWaitMessage(for: u) ?? AnnualLeavePolicy.slotIncreaseRefusal("))
        // Not a dead end: a failed read, or no signal, never waits, and a list opened before the company asks again.
        let wait = try body("private func leaveFiguresWaitMessage(")
        XCTAssertTrue(wait.contains("guard smartCache.isOnline, !leaveFiguresLoaded(for: u), !adjustmentsModel.failed(for: ownerIds) else { return nil }"))
        XCTAssertTrue(wait.contains("adjustmentsModel.listen(backend: firebaseBackend, userIds: adjustmentUserIds)"))
    }

    // MARK: Changing the day part of one's own leave (RULEBOOK 1.198.0)

    func testAHalfDayOpensTheEditorOnlyWhereTheRulebookAllowsIt() throws {
        let view = try source("Views/HolidayView.swift")
        XCTAssertEqual(view.components(separatedBy: "halfDayBookingEditor = b\n").count - 1, 1)
        XCTAssertTrue(view.contains("if maySlotChange(b) {\n                    halfDayBookingEditor = b"))
        let allowed = { (status: String, storedUnder: String, selfBooks: Bool, isAdmin: Bool) in
            CanonicalBusinessEngine.ownLeaveSlotChangeAllowed(
                status: status, userId: storedUnder, operativeId: nil, selfBooks: selfBooks,
                viewer: ["id": "TEST-u", "role": [
                    "isSuperAdmin": false, "isAdmin": isAdmin, "isManager": false, "isOperativeMode": !isAdmin,
                ]]
            )
        }
        guard allowed("pending", "TEST-u", false, false) != nil else {
            throw XCTSkip("the packed script is older than 1.198.0")
        }
        XCTAssertEqual(allowed("pending", "TEST-u", false, false), true, "a request still waiting: everybody")
        XCTAssertEqual(allowed("approved", "TEST-u", false, false), false, "approved: only who may book their own here")
        XCTAssertEqual(allowed("approved", "TEST-u", true, false), true)
        XCTAssertEqual(allowed("approved", "TEST-invite", true, false), false, "stored under an old invitation id")
        XCTAssertEqual(allowed("approved", "TEST-invite", false, true), true, "an admin here may")
    }
}
