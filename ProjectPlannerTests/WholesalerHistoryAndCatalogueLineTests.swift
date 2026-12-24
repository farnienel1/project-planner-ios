import XCTest
@testable import Project_Planner

/// RULEBOOK 1.156.0 §28: a typed material keeps its order unit when it is added to the catalogue, and the quote and order
/// history reads the materials day in the company's time zone. Expected values checked in node.
@MainActor
final class WholesalerHistoryAndCatalogueLineTests: XCTestCase {
    private let admin = CanonicalBusinessEngine.CanonicalStaffAccountRole(
        isSuperAdmin: false, isAdmin: true, isManager: false, isOperativeMode: false
    )

    private func reel() -> MaterialItem {
        var line = MaterialItem(quantity: 1, unit: .drum, material: "Twin cable", addedBy: "TEST-Pat", projectId: UUID(), date: Date())
        line.orderUnit = "Reel"
        line.contentAmount = 50
        line.contentMeasure = "m"
        return line
    }

    private func item(_ line: MaterialItem, catalogue: [[String: Any]], viewer: CanonicalBusinessEngine.CanonicalStaffAccountRole? = nil) -> [String: Any]? {
        CanonicalBusinessEngine.materialCatalogueItemFromLine(
            FirebaseBackend.materialCatalogueLineInput(line),
            catalogue: catalogue,
            viewer: viewer ?? admin,
            newId: "TEST-item",
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            createdByUserId: "TEST-pat",
            createdByName: "TEST-Pat"
        )
    }

    func testAReelIsAddedAsAReel() throws {
        let set = try XCTUnwrap(item(reel(), catalogue: []))
        XCTAssertEqual(set["orderUnit"] as? String, "Reel")
        XCTAssertEqual(set["contentAmount"] as? Double, 50)
        XCTAssertEqual(set["contentMeasure"] as? String, "m")
        XCTAssertEqual(set["name"] as? String, "Twin cable")
        XCTAssertEqual(set["category"] as? String, "Other")
    }

    func testAKnownNameAddsNothing() {
        XCTAssertNil(item(reel(), catalogue: [["name": "TWIN  cable", "productCode": NSNull()]]))
    }

    func testTheHistoryDayIsTheCompanysDay() throws {
        // Midnight of 10 October in London: still 9 October on a phone in New York.
        let materialsDay = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-10-09T23:00:00Z"))
        func isOn(_ key: String) -> Bool {
            CanonicalBusinessEngine.wholesalerSendIsOnDay(
                requestType: "Order",
                sentAt: materialsDay.addingTimeInterval(5_000),
                materialsDate: materialsDay,
                dayKey: key,
                timeZone: "Europe/London"
            )
        }
        XCTAssertTrue(isOn("2026-10-10"))
        XCTAssertFalse(isOn("2026-10-09"))
    }
}
