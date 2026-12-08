import XCTest
@testable import Project_Planner

/// RULEBOOK 1.116.0 §7 (owner report 8 Dec) on iOS through `CanonicalBusinessEngine.payrunSnapshotRows`: a Payrun
/// Snapshot cell links only where its page shows that person — the viewer's own row opens their own page (`mine`),
/// anyone else only when the destination lists them (`overtimeUserSubjects`, `userTimesheetSubjects`); otherwise the
/// link is nil and the cell is plain text. Expected values checked in node against the packed script (rulebook 1.116.0).
@MainActor
final class PayrunSnapshotLinkTests: XCTestCase {
    private let period = PayrunSnapshotPeriod(kind: "custom", start: "2026-11-26", end: "2026-12-25", label: "Custom")

    private func person(_ id: String, _ extra: [String: Any] = [:]) -> [String: Any] {
        var row: [String: Any] = [
            "id": id, "email": "\(id.lowercased())@x.test", "firstName": id, "surname": "Test", "isActive": true,
            "passwordSet": true, "role": "operative", "operativeMode": true, "employmentType": "paye",
        ]
        for (key, value) in extra { row[key] = value }
        return row
    }

    private func rows(viewer: [String: Any]?, timesheetSubjectIds: [String], roster: [[String: Any]]) throws -> [String: PayrunSnapshotRow] {
        let gone = try XCTUnwrap(CanonicalBusinessEngine.parseOvertimeRequestDocument(docId: "TEST-R1", data: [
            "userId": "TEST-gone", "rangeStart": "2026-12-01", "rangeEnd": "2026-12-07", "status": "pending", "lines": [[String: Any]](),
        ]))
        let list = CanonicalBusinessEngine.payrunSnapshotRows(
            roster: roster,
            organization: [:],
            period: period,
            inputs: PayrunSnapshotInputs(overtimeRequests: [gone]),
            bookings: [],
            operatives: [],
            viewer: viewer,
            timesheetSubjectIds: timesheetSubjectIds
        )
        return Dictionary(uniqueKeysWithValues: list.map { ($0.personId, $0) })
    }

    func testCellsLinkOnlyWhereTheirPageShowsThatPerson() throws {
        let admin = person("TEST-ann", ["role": "admin", "operativeMode": false, "adminAccess": true])
        let roster = [
            admin,
            person("TEST-kim"),
            person("TEST-pat", ["employmentType": "self_employed"]),
            person("TEST-gone", ["isActive": false]),
            person("TEST-gho", ["ghost": true, "passwordSet": false]),
        ]
        let byId = try rows(viewer: admin, timesheetSubjectIds: ["TEST-kim", "TEST-pat"], roster: roster)

        // The owner's case: "Report generated: No" for an active person opens Users' Overtime for them.
        let kim = try XCTUnwrap(byId["TEST-kim"])
        XCTAssertEqual(kim.cells.overtime.label, "Report generated: No")
        XCTAssertEqual(kim.cells.overtime.link, PayrunSnapshotLink(kind: "overtime", scope: "users", personId: "TEST-kim", start: period.start, end: period.end))
        XCTAssertEqual(byId["TEST-pat"]?.cells.timesheet.link?.scope, "users")
        // The viewer's own row opens their own page.
        XCTAssertEqual(byId["TEST-ann"]?.cells.overtime.link?.opensOwnPage, true)
        XCTAssertEqual(byId["TEST-ann"]?.cells.overtime.link?.personId, "TEST-ann")
        // Inactive (listed for their request) and a PAYE ghost: plain text.
        XCTAssertNil(byId["TEST-gone"]?.cells.overtime.link)
        XCTAssertNil(byId["TEST-gho"]?.cells.expenses.link)
    }

    func testNoViewerMeansNoLinks() throws {
        let byId = try rows(viewer: nil, timesheetSubjectIds: [], roster: [person("TEST-kim"), person("TEST-pat", ["employmentType": "self_employed"])])
        XCTAssertFalse(byId.isEmpty)
        for row in byId.values {
            XCTAssertNil(row.cells.timesheet.link)
            XCTAssertNil(row.cells.overtime.link)
            XCTAssertNil(row.cells.expenses.link)
            XCTAssertNil(row.cells.priceWork.link)
        }
    }
}
