import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.156.0 §28 `wholesalerFields`: a wholesaler save keeps what the phone does not know about a contact,
/// also when the contact was stored without an id. Swift only passes the stored list as it is and writes the result.
/// 1.174.0: only what this person changed since they opened the wholesaler is written, so a colleague's change stays.
@MainActor
final class WholesalerSaveTests: XCTestCase {
    private let made = Timestamp(seconds: 1_700_000_000, nanoseconds: 123_000_000)

    private var storedContacts: [[String: Any]] {
        [
            ["name": "TEST-Sam", "email": "sam@test.com", "createdAt": made, "branch": "TEST-Leeds"],
            ["id": "TEST-B", "name": "TEST-No email", "createdAt": made],
        ]
    }

    private func wholesaler(_ contacts: [[String: Any]]) throws -> Wholesaler {
        try XCTUnwrap(FirebaseBackend.wholesaler(documentId: "TEST-W1", data: ["name": "TEST-Supplies", "contacts": contacts, "createdAt": made]))
    }

    private func rows(_ payload: [String: Any]) throws -> [[String: Any]] {
        try XCTUnwrap(payload["contacts"] as? [[String: Any]])
    }

    /// The fields saving `item` writes over a document that is still as it was opened.
    private func saveFields(_ item: Wholesaler, stored contacts: [[String: Any]]) throws -> [String: Any] {
        try FirebaseBackend.wholesalerPayload(item, opened: try wholesaler(contacts), stored: ["name": "TEST-Supplies", "contacts": contacts])
    }

    func testAContactStoredWithoutAnIdKeepsItsOtherFields() throws {
        var item = try wholesaler(storedContacts)
        item.contacts[0].phone = "07700 900123"
        let payload = try saveFields(item, stored: storedContacts)
        let saved = try rows(payload)
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(saved[0]["branch"] as? String, "TEST-Leeds")
        XCTAssertEqual(saved[0]["phone"] as? String, "07700 900123")
        XCTAssertEqual(saved[0]["createdAt"] as? Timestamp, made)
        XCTAssertEqual(payload["primaryContactId"] as? String, saved[0]["id"] as? String)
        XCTAssertNil(saved[1]["phone"], "no empty mobile is written on a contact that never had one")
    }

    /// A contact already stored without an email stays; a half-filled new row does not.
    func testAHalfFilledNewContactIsDroppedAndAStoredOneStays() throws {
        var item = try wholesaler(storedContacts)
        item.contacts.append(WholesalerContact(name: "TEST-New", email: "new@test.com"))
        item.contacts.append(WholesalerContact(name: "TEST-Half", email: ""))
        let saved = try rows(saveFields(item, stored: storedContacts))
        XCTAssertEqual(saved.compactMap { $0["name"] as? String }, ["TEST-Sam", "TEST-No email", "TEST-New"])
        XCTAssertTrue(saved[2]["createdAt"] is Timestamp)
    }

    /// Only spaces typed as the contact, or the last contact removed: saved with no contacts, as before.
    func testAWholesalerWithNoUsableContactIsSavedWithNone() throws {
        let stored: [[String: Any]] = [["id": "TEST-A", "name": "TEST-Sam", "email": "sam@test.com", "createdAt": made, "isPrimary": true]]
        var blank = try wholesaler(stored)
        blank.trade = " Electrical "
        blank.contacts[0].name = " "
        blank.contacts[0].email = " "
        var removed = try wholesaler(stored)
        removed.contacts = []
        for item in [blank, removed] {
            let fields = try saveFields(item, stored: stored)
            XCTAssertNil(fields["name"], "the name was not changed, so it is not written")
            XCTAssertEqual(try rows(fields).count, 0)
            XCTAssertTrue(fields["primaryContactId"] is NSNull)
        }
        XCTAssertEqual(try saveFields(blank, stored: stored)["trade"] as? String, "Electrical")
        blank.name = " "
        XCTAssertThrowsError(try saveFields(blank, stored: stored)) { error in
            XCTAssertEqual(error.localizedDescription, "Add the wholesaler’s name.")
        }
    }

    /// Ann opens the wholesaler with Sam; a colleague adds Col and the trade; Ann changes the address. Both changes are
    /// kept: before, Ann's save wrote the list and the trade as her screen had opened them.
    func testAColleaguesContactAndTradeStay() throws {
        let sam: [String: Any] = ["id": "TEST-A", "name": "TEST-Sam", "email": "sam@test.com", "createdAt": made, "isPrimary": true]
        let col: [String: Any] = ["id": "TEST-C", "name": "TEST-Col", "email": "col@test.com", "createdAt": made, "isPrimary": false]
        let opened = try wholesaler([sam])
        var form = opened
        form.address = "1 High St"
        let stored: [String: Any] = ["name": "TEST-Supplies", "trade": "Electrical", "contacts": [sam, col], "primaryContactId": "TEST-A", "createdAt": made]
        let fields = try FirebaseBackend.wholesalerPayload(form, opened: opened, stored: stored)
        XCTAssertEqual(fields["address"] as? String, "1 High St")
        XCTAssertNil(fields["trade"], "the colleague's trade is not written over")
        XCTAssertNil(fields["name"])
        XCTAssertEqual(try rows(fields).compactMap { $0["name"] as? String }, ["TEST-Sam", "TEST-Col"])
        XCTAssertEqual(try rows(fields)[1]["createdAt"] as? Timestamp, made)

        // Taking Sam off takes off only Sam.
        form.contacts = []
        XCTAssertEqual(
            try rows(FirebaseBackend.wholesalerPayload(form, opened: opened, stored: stored)).compactMap { $0["name"] as? String },
            ["TEST-Col"]
        )
    }

    /// A wholesaler that is not stored yet is written whole, whatever the screen opened with.
    func testANewWholesalerIsWrittenWhole() throws {
        let item = try wholesaler([["id": "TEST-A", "name": "TEST-Sam", "email": "sam@test.com", "createdAt": made]])
        for opened in [nil, item] {
            let fields = try FirebaseBackend.wholesalerPayload(item, opened: opened, stored: nil)
            XCTAssertEqual(fields["name"] as? String, "TEST-Supplies")
            XCTAssertEqual(try rows(fields).count, 1)
        }
    }

    /// A time goes back to the server exactly: whole seconds and whole milliseconds, not the nearest `Date`.
    func testATimeInMillisecondsKeepsItsMillisecond() {
        for ms in 0..<1000 {
            let stamp = ScriptFirestoreValue.timestamp(ms: 1_700_000_000_000 + ms)
            XCTAssertEqual(stamp, Timestamp(seconds: 1_700_000_000, nanoseconds: Int32(ms) * 1_000_000), "\(ms) ms")
        }
        XCTAssertEqual(ScriptFirestoreValue.timestamp(ms: -1), Timestamp(seconds: -1, nanoseconds: 999_000_000), "before 1970")
        XCTAssertNil(ScriptFirestoreValue.timestamp(ms: 1e18), "Firestore holds no such year")
        XCTAssertNil(ScriptFirestoreValue.timestamp(ms: true))
        XCTAssertNil(ScriptFirestoreValue.timestamp(ms: nil))
    }

    func testAClearedMobileIsStoredEmpty() throws {
        let stored: [[String: Any]] = [["id": "TEST-A", "name": "TEST-Sam", "email": "sam@test.com", "phone": "1", "createdAt": made, "isPrimary": true]]
        var item = try wholesaler(stored)
        item.contacts[0].phone = ""
        XCTAssertEqual(try rows(saveFields(item, stored: stored))[0]["phone"] as? String, "")
    }

    /// A refused save or delete is said in the website's words; the rulebook's own words stay.
    func testARefusedSaveOrDeleteIsSaid() throws {
        let noRight = NSError(domain: "FIRFirestoreErrorDomain", code: 7)
        XCTAssertEqual(WholesalerEditorSheet.saveRefusal(noRight), "Could not save this wholesaler. Try again.")
        XCTAssertEqual(WholesalerEditorSheet.notDeletedMessage, "Could not delete this wholesaler. Try again.")
        XCTAssertEqual(
            WholesalerEditorSheet.saveRefusal(RecordDeletedElsewhereError(collection: "wholesalers", documentId: "TEST-W1")),
            RecordDeletedElsewhereError.message
        )
        let noName = NSError(domain: "WholesalerNotSaved", code: 0, userInfo: [NSLocalizedDescriptionKey: "TEST-Add a name."])
        XCTAssertEqual(WholesalerEditorSheet.saveRefusal(noName), "TEST-Add a name.")

        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let screen = try String(contentsOf: root.appendingPathComponent("Project Planner/Views/WholesalersRevampViews.swift"), encoding: .utf8)
        for (function, words) in [("private func save() async {", "saveRefusal = Self.saveRefusal(error)"),
                                  ("private func deleteWholesaler() async {", "deleteRefusal = Self.notDeletedMessage")] {
            let body = String(try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: function, in: screen)))
            let failed = try XCTUnwrap(body.range(of: "} catch {"))
            XCTAssertTrue(body[failed.upperBound...].contains(words), function)
        }
    }
}
