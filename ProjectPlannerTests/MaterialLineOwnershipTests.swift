//
//  MaterialLineOwnershipTests.swift
//  ProjectPlannerTests
//
//  RULEBOOK 1.156.0 §16, §28: which material lines an operative may change, and when a material is already in the
//  catalogue, are asked from the script with the same answers as before.
//

import XCTest
@testable import Project_Planner

final class MaterialLineOwnershipTests: XCTestCase {
    private func allowed(owner: String?, addedBy: String, accountEmail: String? = nil) -> Bool {
        CanonicalBusinessEngine.operativeCanManageMaterialLine(
            userId: "U1", fullName: "Ann Bell", email: "ann@x.co", accountName: nil, accountEmail: accountEmail,
            addedByUserId: owner, addedBy: addedBy
        )
    }

    func testAnOperativeChangesOnlyTheirOwnLines() {
        XCTAssertTrue(allowed(owner: "U1", addedBy: "Someone else"))
        XCTAssertFalse(allowed(owner: "U2", addedBy: "Ann Bell"), "the stored account decides")
        XCTAssertTrue(allowed(owner: nil, addedBy: " ann bell "), "an older line, by name")
        XCTAssertTrue(allowed(owner: nil, addedBy: "ANN@x.co"), "an older line, by email")
        XCTAssertFalse(allowed(owner: nil, addedBy: ""))
        XCTAssertFalse(allowed(owner: nil, addedBy: "login@x.co"))
        XCTAssertTrue(allowed(owner: nil, addedBy: "login@x.co", accountEmail: "login@x.co"))
    }

    func testAMaterialAlreadyInTheCatalogue() {
        let catalogue: [(id: String, name: String, productCode: String?)] = [
            (id: "A", name: "2.5mm Twin", productCode: nil),
            (id: "B", name: "2.5mm  twin ", productCode: "TW25"),
        ]
        func match(_ name: String, _ code: String?) -> String? {
            CanonicalBusinessEngine.materialCatalogueDuplicateId(name: name, productCode: code, catalogue: catalogue)
        }
        XCTAssertEqual(match("2.5MM twin", "tw25"), "B")
        XCTAssertEqual(match("2.5mm twin", nil), "A")
        XCTAssertNil(match("2.5mm twin", "OTHER"))
        XCTAssertNil(match("  ", nil))
    }
}
