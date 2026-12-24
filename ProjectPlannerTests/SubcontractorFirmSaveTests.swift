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
}
