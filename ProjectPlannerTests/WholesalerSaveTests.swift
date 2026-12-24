import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.156.0 §28 `wholesalerFields`: a wholesaler save keeps what the phone does not know about a contact,
/// also when the contact was stored without an id. Swift only passes the stored list as it is and writes the result.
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

    func testAContactStoredWithoutAnIdKeepsItsOtherFields() throws {
        var item = try wholesaler(storedContacts)
        item.contacts[0].phone = "07700 900123"
        let payload = try FirebaseBackend.wholesalerPayload(item, storedContacts: storedContacts)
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
        let saved = try rows(FirebaseBackend.wholesalerPayload(item, storedContacts: storedContacts))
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
            let payload = try FirebaseBackend.wholesalerPayload(item, storedContacts: stored)
            XCTAssertEqual(payload["name"] as? String, "TEST-Supplies")
            XCTAssertEqual(try rows(payload).count, 0)
            XCTAssertTrue(payload["primaryContactId"] is NSNull)
        }
        XCTAssertEqual(try FirebaseBackend.wholesalerPayload(blank, storedContacts: stored)["trade"] as? String, "Electrical")
        blank.name = " "
        XCTAssertThrowsError(try FirebaseBackend.wholesalerPayload(blank, storedContacts: stored))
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
        XCTAssertEqual(try rows(FirebaseBackend.wholesalerPayload(item, storedContacts: stored))[0]["phone"] as? String, "")
    }
}
