import XCTest
@testable import Project_Planner

/// RULEBOOK 1.201.0 on iOS through `CanonicalBusinessEngine`: a variation line typed but not added, the days left after
/// the days a person picks, and the first day of a new line on an earlier timesheet.
@MainActor
final class Rulebook1201Tests: XCTestCase {
    func testSaveOfAVariationNamesTheLineThatIsNotAdded() {
        XCTAssertEqual(
            CanonicalBusinessEngine.variationOpenLineMessage([VariationOpenLine(kind: "labour", name: "Electrician", hours: 8)]),
            "The labour line (Electrician, 8 hrs) is not added yet. Add it or clear it first."
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.variationOpenLineMessage([
                VariationOpenLine(kind: "labour", name: ""), VariationOpenLine(kind: "custom", name: " ", typed: true),
            ]),
            "The custom item is not added yet. Add it or clear it first."
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.variationOpenLineMessage([VariationOpenLine(kind: "material", name: "Cable tray", editing: true)]),
            "The change to the material (Cable tray) is not saved yet. Update it or cancel it first."
        )
        XCTAssertNil(CanonicalBusinessEngine.variationOpenLineMessage([VariationOpenLine(kind: "labour", name: "", hours: 8)]))
        XCTAssertNil(CanonicalBusinessEngine.variationOpenLineMessage([]))
    }

    func testDaysPickedForNextYearComeOffNextYear() throws {
        let inputs = AnnualLeaveAllowanceInputs(
            daysPerYear: 25, startMonth: 1, endMonth: 12, nonWorkingDayKeys: [], maxCarryOverDays: nil
        )
        func after(_ days: [String]) throws -> (text: String, over: Bool) {
            try XCTUnwrap(CanonicalBusinessEngine.leaveRemainingAfterPicks(
                picks: days.map { (dayKey: $0, timeSlot: "FULL DAY") },
                records: [.init(startDayKey: "2026-02-02", endDayKey: "2026-03-05", timeSlot: "FULL DAY", status: "approved")],
                balance: inputs, todayKey: "2026-12-27", timeZone: "Europe/London"
            ))
        }
        XCTAssertEqual(try after(["2026-12-29"]).text, "0")
        XCTAssertTrue(try after(["2026-12-29", "2026-12-30"]).over)
        let next = try after(["2027-02-01", "2027-02-02"])
        XCTAssertEqual(next.text, "23 in Jan 2027 – Dec 2027")
        XCTAssertFalse(next.over)
    }

    func testANewLineStartsOnADayOfItsTimesheet() throws {
        func day(_ key: String) throws -> Date { try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: key)) }
        let sheet = (1...15).map { String(format: "2026-12-%02d", $0) }
        func first(_ today: String, _ days: [String]? = nil) throws -> String {
            CanonicalBusinessEngine.dayKey(for: CanonicalBusinessEngine.timesheetEntryStartDay(dayKeys: days ?? sheet, today: try day(today)))
        }
        XCTAssertEqual(try first("2026-12-10"), "2026-12-10")
        XCTAssertEqual(try first("2026-12-27"), "2026-12-15")
        XCTAssertEqual(try first("2026-11-20"), "2026-12-01")
        // PAYE since the 10th: a PAYE day pays nothing on a timesheet.
        XCTAssertEqual(try first("2026-12-12", Array(sheet.prefix(9))), "2026-12-09")
        XCTAssertEqual(try first("2026-12-12", []), "2026-12-12")
    }

    /// What the pages must keep doing, read from their source as the other guard tests do.
    func testThePagesAskTheRulebook() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        }
        let editor = try source("Project Planner/Views/Variations/VariationEditorSheet.swift")
        XCTAssertTrue(editor.contains("saveStopped = openLineMessage != nil\n        guard !saveStopped else {"))
        XCTAssertTrue(editor.contains("if customComposer.id == removed.id { customComposer = Self.freshCustom }"))
        XCTAssertTrue(editor.contains("if subcontractorComposer.id == removed.id { subcontractorComposer = Self.freshSubcontractor }"))
        let sheets = try source("Project Planner/Views/InvoicingView.swift")
        XCTAssertEqual(sheets.components(separatedBy: "Entry?, sheetDays: sheetDays) {").count, 5)
        XCTAssertFalse(sheets.contains("please go to the signed off timesheets page, export it"))
    }
}
