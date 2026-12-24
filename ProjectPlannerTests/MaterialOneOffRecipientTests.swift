import XCTest
@testable import Project_Planner

/// RULEBOOK 1.160.0 §28 (owner 23 Dec) `materialOneOffRecipientsWith`: a one-off address typed again replaces the listed
/// one, and a fourth typed address is refused with a message instead of being left out of the send. Expected values
/// checked in node.
final class MaterialOneOffRecipientTests: XCTestCase {
    private let three = ["pat@site.test", "bo@site.test", "cy@site.test"]

    private func with(_ listed: [String], typed: String, saved: [String] = [], sender: String? = "me@site.test") throws -> (order: [Int], message: String?) {
        try XCTUnwrap(CanonicalBusinessEngine.materialOneOffRecipientsWith(
            listed: listed, typed: typed, savedContactEmails: saved, senderEmail: sender
        ))
    }

    func testAFourthTypedAddressIsRefusedWithTheMessage() throws {
        let answer = try with(three, typed: "di@site.test")
        XCTAssertEqual(answer.order, [0, 1, 2])
        XCTAssertEqual(answer.message, CanonicalBusinessEngine.materialOrderTypedRecipientsMessage)
    }

    func testTheSameAddressTypedAgainReplacesTheListedOneEvenAtThree() throws {
        let answer = try with(three, typed: "PAT@site.test")
        XCTAssertEqual(answer.order, [1, 2, 3], "the listed Pat goes, the typed one is last")
        XCTAssertNil(answer.message)
    }

    func testASavedContactOrTheSendersOwnAddressTakesNoPlace() throws {
        XCTAssertEqual(try with(three, typed: "sales@firm.test", saved: ["Sales@firm.test"]).order, [0, 1, 2, 3])
        XCTAssertEqual(try with(three, typed: "me@site.test").order, [0, 1, 2, 3])
    }

    func testARowCountsOnceItHasANameAndAnEmail() {
        let typed = CanonicalBusinessEngine.materialOneOffRecipient(name: " Di ", email: " di@site.test ")
        XCTAssertEqual(typed?.name, "Di")
        XCTAssertEqual(typed?.email, "di@site.test")
        XCTAssertNil(CanonicalBusinessEngine.materialOneOffRecipient(name: "", email: "di@site.test"))
        XCTAssertNil(CanonicalBusinessEngine.materialOneOffRecipient(name: "Di", email: "di"))
        XCTAssertTrue(CanonicalBusinessEngine.materialOneOffNeedsName(name: " ", email: "di@site.test"))
        XCTAssertFalse(CanonicalBusinessEngine.materialOneOffNeedsName(name: "Di", email: "di@site.test"))
        XCTAssertEqual(CanonicalBusinessEngine.materialOneOffNeedsNameMessage, "Add a name to include this email.")
    }
}
