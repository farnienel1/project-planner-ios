import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.156.0 §30 `subcontractorFirmFields`: a firm save lays its operatives over the stored list. Swift only
/// passes the firm, the firm as opened and the stored list, and writes the result.
@MainActor
final class SubcontractorFirmSaveTests: XCTestCase {
    private let made = Timestamp(seconds: 1_700_000_000, nanoseconds: 123_000_000)

    private func stored(_ id: String, _ name: String, extra: [String: Any] = [:]) -> [String: Any] {
        var row: [String: Any] = [
            "id": id, "name": name, "email": "", "contactNumber": "", "position": "Installer", "tradeType": "Installer", "createdAt": made,
        ]
        for (key, value) in extra { row[key] = value }
        return row
    }

    private func document(_ contacts: [[String: Any]]) -> [String: Any] {
        ["name": "TEST-Firm", "subcontractorType": "Electrical", "contacts": contacts, "createdAt": made]
    }

    private func firm(_ contacts: [[String: Any]]) throws -> Subcontractor {
        try XCTUnwrap(FirebaseBackend.subcontractors(fromDocuments: [(id: "TEST-F1", data: document(contacts))], organizationId: "TEST-O").first)
    }

    private func names(_ payload: [String: Any]) -> [String] {
        ((payload["contacts"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }
    }

    /// Ann opens the firm with Sam; Ben is added on another device; Ann changes the firm's name.
    func testAnOperativeAddedElsewhereStaysAndOnlyTheNameIsWritten() throws {
        let sam = stored("TEST-SAM", "Sam", extra: ["cardNumber": "123"])
        let ben = stored("TEST-BEN", "Ben")
        let opened = try firm([sam])
        var form = opened
        form.name = "TEST-Firm 2"
        let payload = try FirebaseBackend.subcontractorEditPayload(form, opened: opened, storedContacts: [sam, ben])
        XCTAssertEqual(names(payload), ["Sam", "Ben"])
        let rows = try XCTUnwrap(payload["contacts"] as? [[String: Any]])
        XCTAssertEqual(rows[0]["cardNumber"] as? String, "123", "a field this app does not know stays")
        XCTAssertEqual(rows[0]["createdAt"] as? Timestamp, made, "the created time goes back as stored")

        let write = try XCTUnwrap(CanonicalBusinessEngine.peopleDocumentWrite("subcontractorWriteFields", before: document([sam, ben]), next: payload))
        XCTAssertEqual(write.setKeys.filter { $0 != "updatedAt" }, ["name"])
        XCTAssertEqual(write.removeKeys, [])
    }

    /// RULEBOOK 1.174.0 §30: Ann opens the firm; a colleague changes its trade and website and Sam's phone; Ann changes
    /// the firm's name and Sam's email. Before, Ann's save put the trade, website and phone back as she had opened them.
    func testAColleaguesFirmDetailsAndPhoneStay() throws {
        let opened = try firm([stored("TEST-SAM", "Sam")])
        var form = opened
        form.name = "TEST-Firm 2"
        form.contacts[0].email = "sam@example.test"
        let payload = try FirebaseBackend.subcontractorEditPayload(
            form, opened: opened, storedContacts: [stored("TEST-SAM", "Sam", extra: ["contactNumber": "07700 900123"])]
        )
        XCTAssertEqual(payload["name"] as? String, "TEST-Firm 2")
        XCTAssertNil(payload["subcontractorType"], "not changed here, so not written")
        XCTAssertNil(payload["website"])
        XCTAssertNil(payload["address"])
        let sam = try XCTUnwrap((payload["contacts"] as? [[String: Any]])?.first)
        XCTAssertEqual(sam["contactNumber"] as? String, "07700 900123")
        XCTAssertEqual(sam["email"] as? String, "sam@example.test")
    }

    func testRemovingAnOperativeRemovesOnlyThatOne() throws {
        let sam = stored("TEST-SAM", "Sam")
        let ben = stored("TEST-BEN", "Ben")
        let opened = try firm([sam])
        var form = opened
        form.contacts = []
        XCTAssertEqual(names(try FirebaseBackend.subcontractorEditPayload(form, opened: opened, storedContacts: [sam, ben])), ["Ben"])
    }

    func testAnOperativeRemovedElsewhereDoesNotComeBack() throws {
        let sam = stored("TEST-SAM", "Sam")
        let ben = stored("TEST-BEN", "Ben")
        let opened = try firm([sam, ben])
        var form = opened
        form.address = "1 High St"
        XCTAssertEqual(names(try FirebaseBackend.subcontractorEditPayload(form, opened: opened, storedContacts: [sam])), ["Sam"])
    }

    func testANewOperativeIsAddedWithATimestamp() throws {
        let sam = stored("TEST-SAM", "Sam")
        let ben = stored("TEST-BEN", "Ben")
        let opened = try firm([sam])
        var form = opened
        form.contacts.append(SubcontractorContact(name: "New", email: "", contactNumber: "", position: .supervisor))
        let payload = try FirebaseBackend.subcontractorEditPayload(form, opened: opened, storedContacts: [sam, ben])
        XCTAssertEqual(names(payload), ["Sam", "Ben", "New"])
        let rows = try XCTUnwrap(payload["contacts"] as? [[String: Any]])
        XCTAssertTrue(rows[2]["createdAt"] is Timestamp)
        XCTAssertEqual(rows[2]["position"] as? String, "Supervisor")
    }

    // MARK: The save (checked in the source: it needs the server and a screen)

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("Project Planner/\(path)"), encoding: .utf8)
    }

    /// An edit is laid over the list the server holds, read in the same save, never over the list in memory.
    func testAnEditIsLaidOverTheStoredList() throws {
        let save = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(
            startingAt: "func saveSubcontractor(_ subcontractor: Subcontractor, opened: Subcontractor?,",
            in: try source("FirebaseBackend.swift")
        ))
        XCTAssertTrue(save.contains("writeOperationsDocument(ref, writeFields: \"subcontractorWriteFields\") { stored in"))
        XCTAssertTrue(save.contains("subcontractorEditPayload(subcontractor, opened: opened, storedContacts: stored[\"contacts\"])"))
        XCTAssertTrue(save.contains("RecordDeletedElsewhereError("), "a firm deleted elsewhere is not made again")
    }

    /// Both saves send the firm as it was opened and clear the message an earlier refused save left.
    func testBothScreensSendTheOpenedFirmAndClearTheOldMessage() throws {
        let screen = try source("Views/SubcontractorsView.swift")
        XCTAssertEqual(screen.components(separatedBy: "saveSubcontractor(subcontractor, opened: opened, mode:").count, 3)
        XCTAssertEqual(screen.components(separatedBy: "subcontractorStore.errorMessage = nil").count, 3)
        // One id per form: a second tap on Save writes the same firm again, never another one.
        XCTAssertTrue(screen.contains("@State private var newFirmId = UUID()"))
        XCTAssertTrue(screen.contains("existingSubcontractor?.id ?? newFirmId"))
    }

    /// A firm written with a small letter stood after Z on the phone and between the A's on the website.
    func testFirmsStandByNameWithoutRegardToCapitals() throws {
        let firms = ["Zeta", "beta", "Alpha", "acme"].map { Subcontractor(name: $0, subcontractorType: "TEST") }
        XCTAssertEqual(firms.sorted(by: Subcontractor.byName).map(\.name), ["acme", "Alpha", "beta", "Zeta"])
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        for path in ["Core/SubcontractorStore.swift", "Views/ScheduleSubcontractorView.swift", "Views/SubcontractorsView.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent("Project Planner/\(path)"), encoding: .utf8)
            XCTAssertTrue(source.contains(".sorted(by: Subcontractor.byName)"), path)
        }
    }
}
