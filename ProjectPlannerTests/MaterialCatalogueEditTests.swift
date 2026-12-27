//
//  MaterialCatalogueEditTests.swift
//  ProjectPlannerTests
//
//  Two people have one catalogue item open. The save compared the form with the item as the server held it at that moment,
//  so everything the first person had changed was written back to the older value of the second person's form.
//

import XCTest
@testable import Project_Planner

@MainActor
final class MaterialCatalogueEditTests: XCTestCase {

    private func item() -> MaterialCatalogItem {
        MaterialCatalogItem(
            id: UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!, name: "Cable", brand: "Pirelli", productCode: "C-1",
            defaultUnit: .number, category: "Electrical", createdAt: Date(timeIntervalSince1970: 1_790_000_000),
            createdByUserId: "u1", createdByName: "Sam"
        )
    }

    func testOnlyWhatThisPersonChangedIsWritten() throws {
        let opened = item()
        var mine = opened
        mine.name = "Cable 2.5mm"
        var theirs = opened
        theirs.category = "First fix"

        let payload = try XCTUnwrap(FirebaseBackend.materialCatalogueItemPayload(mine))
        let openedPayload = try XCTUnwrap(FirebaseBackend.materialCatalogueItemPayload(opened))
        let write = try XCTUnwrap(CanonicalBusinessEngine.peopleDocumentWrite(
            "materialCatalogueItemWriteFields", before: openedPayload, next: payload
        ))
        XCTAssertEqual(write.firestoreFields(from: payload)["name"] as? String, "Cable 2.5mm")
        XCTAssertFalse(write.setKeys.contains("category") || write.removeKeys.contains("category"))

        // Compared with the stored item, the other person's category was taken back.
        let stored = try XCTUnwrap(FirebaseBackend.materialCatalogueItemPayload(theirs))
        let before = try XCTUnwrap(CanonicalBusinessEngine.peopleDocumentWrite("materialCatalogueItemWriteFields", before: stored, next: payload))
        XCTAssertTrue(before.setKeys.contains("category"))
    }

    func testTheEditFormSendsTheItemItOpened() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func source(_ path: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent("Project Planner/\(path)"), encoding: .utf8)
        }
        XCTAssertTrue(try source("Views/MaterialsCatalogueFlow.swift").contains("store.save(updated, opened: item, mode: .update)"))
        let save = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "func saveMaterialCatalogueItem(", in: try source("FirebaseBackend.swift")))
        XCTAssertTrue(save.contains("previousPayload: openedPayload"))
    }
}
