import XCTest
@testable import Project_Planner

/// The material form closed before the save had begun: a refused save lost the name, code, size and quantity, and the
/// reason came up on the page behind, if at all. The form now closes only once the item is saved.
@MainActor
final class CatalogueFormKeepsTests: XCTestCase {
    private func screen() throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner/Views/MaterialsCatalogueFlow.swift"), encoding: .utf8)
    }

    private func body(_ start: String, in text: String) throws -> String {
        String(try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: start, in: text), start))
    }

    func testTheMaterialFormClosesOnlyOnceItIsSaved() throws {
        let form = try body("private struct MaterialCatalogueEditorSheet: View {", in: try screen())
        let save = try body("private func save(_ item: MaterialCatalogItem) {", in: form)
        XCTAssertTrue(save.contains("guard !isSaving else { return }"), "a second press does nothing")
        let saved = try XCTUnwrap(save.range(of: "saveRefusal = await onSave(item)"))
        let closed = try XCTUnwrap(save.range(of: "if saveRefusal == nil { dismiss() }"))
        XCTAssertLessThan(saved.lowerBound, closed.lowerBound)
        // Save, a new item and "Add anyway" all go through it; only Cancel closes the form otherwise.
        XCTAssertEqual(form.components(separatedBy: "onSave(item)").count - 1, 1)
        XCTAssertEqual(form.components(separatedBy: "dismiss()").count - 1, 2)
        XCTAssertTrue(form.contains(".disabled(isSaving || name."))
        XCTAssertTrue(form.contains("Text(saveRefusal ?? \"\")"))
        XCTAssertTrue(form.contains("existingId = newItemId"), "a second press never makes a second item")
    }

    /// Reason where the person is: in the open form or on the open page of the item, else on the catalogue.
    func testTheReasonIsShownWhereThePersonIs() throws {
        let screen = try screen()
        XCTAssertTrue(screen.contains("if !showingAdd { saveError = error.localizedDescription }"))
        XCTAssertTrue(screen.contains("if editItem?.id != item.id { saveError = error.localizedDescription }"))
        XCTAssertTrue(screen.contains("if selectedItem?.id != item.id { deleteError = error.localizedDescription }"))
        let detail = try body("private struct MaterialCatalogueDetailView: View {", in: screen)
        XCTAssertTrue(detail.contains("deleteRefusal = await onDelete()"))
        XCTAssertTrue(detail.contains("Text(deleteRefusal ?? \"\")"))
    }

    /// With no company open nothing was written and the form was told it had been.
    func testASaveOrDeleteWithNoCompanyOpenIsSaid() async {
        let store = MaterialCatalogStore()
        let item = MaterialCatalogItem(
            id: UUID(), name: "TEST-Cable", brand: "", productCode: nil, defaultUnit: .number, category: "Other",
            createdAt: Date(), createdByUserId: "TEST-1", createdByName: "TEST-Sam"
        )
        do {
            try await store.save(item, opened: nil, mode: .create)
            XCTFail("a save that wrote nothing is said")
        } catch {
            XCTAssertEqual(error.localizedDescription, FirebaseBackend.companyNotOpenedMessage)
        }
        do {
            try await store.delete(item.id)
            XCTFail("a delete that wrote nothing is said")
        } catch {
            XCTAssertEqual(error.localizedDescription, FirebaseBackend.companyNotOpenedMessage)
        }
        XCTAssertTrue(store.items.isEmpty)
    }
}
