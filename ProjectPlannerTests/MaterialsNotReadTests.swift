import XCTest
@testable import Project_Planner

/// A job's materials that could not be read say so, never "No materials for this day": that reads as "nothing was
/// ordered", and the same things are ordered twice.
final class MaterialsNotReadTests: XCTestCase {
    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner/\(path)"), encoding: .utf8)
    }

    /// A failed read, and an empty answer from this phone's own copy, are both "not read".
    func testTheMaterialsPageKeepsWhetherItWasRead() throws {
        let page = try source("Views/MaterialsView.swift")
        XCTAssertTrue(page.contains("listNotRead = ListNotRead.notRead(rows: merged.count, fromServer: read.fromServer)"))
        let failed = try XCTUnwrap(page.range(of: "Error loading materials:"))
        XCTAssertTrue(page[failed.upperBound...].prefix(200).contains("listNotRead = materials.isEmpty"))
        XCTAssertEqual(page.components(separatedBy: "listNotRead: listNotRead,").count - 1, 2, "both the operative's and the manager's page")
        XCTAssertTrue(try source("FirebaseBackend.swift").contains("return (materials, !snapshot.metadata.isFromCache)"))
    }

    /// The two pages use the words of the other lists that could not be read.
    func testBothPagesSayIt() throws {
        let operative = try source("Views/MaterialsProjectListUI.swift")
        XCTAssertTrue(operative.contains(#"ListNotRead.title("", list: "materials", notRead: true)"#))
        XCTAssertTrue(operative.contains(#"ListNotRead.message("", notRead: true)"#))
        let manager = try source("Views/AdminManagerMaterialsView.swift")
        XCTAssertTrue(manager.contains(#"list: "materials", notRead: listNotRead))"#))
        XCTAssertTrue(manager.contains(#"ListNotRead.message("Add what you need delivered on this day.", notRead: listNotRead)"#))
        XCTAssertEqual(ListNotRead.title("No materials for this day", list: "materials", notRead: true), "Couldn\u{2019}t load materials")
        XCTAssertEqual(ListNotRead.title("No materials for this day", list: "materials", notRead: false), "No materials for this day")
    }
}
