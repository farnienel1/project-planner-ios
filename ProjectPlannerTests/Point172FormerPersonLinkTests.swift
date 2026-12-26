import XCTest
@testable import Project_Planner

/// Owner list point 172: linking a deleted person's old records when somebody is added with their email, as on the website.
/// Expected values were checked in node against the packed scripts of rulebook 1.190.0 and 1.194.0.
@MainActor
final class Point172FormerPersonLinkTests: XCTestCase {
    private let jane: [String: Any] = [
        "id": "u-old", "displayName": "TEST Jane", "email": "jane@site.test", "personIds": ["u-old", "op-1", "op-2"],
        "deletedAtMs": 1,
    ]

    private func link(roster: [[String: Any]] = [], operatives: [[String: Any]] = []) -> [String]? {
        FormerPersonLink.writeFields(
            personId: "u-new", formerPeople: [jane], people: FormerLinkPeople(roster: roster, operatives: operatives),
            actorUserId: "u-admin"
        )?.ids
    }

    private func offered(roster: [[String: Any]], operatives: [[String: Any]]? = nil) -> Int {
        FormerPersonLink.offered(email: " JANE@site.test ", formerPeople: [jane], roster: roster, operatives: operatives).count
    }

    /// A script older than 1.192.0 would link a colleague's Operatives entry: then nobody is offered at all.
    func testNothingIsOfferedWhileTheScriptWouldLinkAColleaguesEntry() {
        let ids = link(operatives: [["id": "op-1", "email": "sam@site.test"], ["id": "op-2", "email": "sam@site.test"]])
        XCTAssertEqual(FormerPersonLink.leavesOutColleaguesEntries, ids == ["u-old"])
        XCTAssertEqual(offered(roster: []), FormerPersonLink.leavesOutColleaguesEntries ? 1 : 0)
        XCTAssertEqual(
            FormerPersonLink.offered(email: "somebody@site.test", formerPeople: [jane], roster: [], operatives: []).count, 0
        )
    }

    func testAnIdSomebodyGoesByNowIsNeitherOfferedNorLinked() {
        let sam: [String: Any] = ["id": "u-sam", "email": "sam@site.test", "formerUserIds": ["u-old", "op-1", "op-2"]]
        XCTAssertEqual(offered(roster: [sam]), 0)
        XCTAssertNil(link(roster: [sam]))
        XCTAssertEqual(link(roster: [["id": "u-sam", "email": "sam@site.test", "formerUserIds": ["op-1"]]]), ["u-old", "op-2"])
    }

    func testNothingIsLinkedWhenThePeopleCouldNotBeRead() {
        XCTAssertNil(FormerPersonLink.writeFields(personId: "u-new", formerPeople: [jane], people: nil, actorUserId: "u-admin"))
    }

    func testWhoWroteItGoesWithTheLink() throws {
        let write = try XCTUnwrap(FormerPersonLink.writeFields(
            personId: "u-new", formerPeople: [jane], people: FormerLinkPeople(roster: [], operatives: []), actorUserId: "u-admin"
        ))
        XCTAssertEqual(write.ids, ["u-old", "op-1", "op-2"])
        XCTAssertEqual(write.set["updatedBy"] as? String, "u-admin")
        XCTAssertEqual(write.set["updatedFrom"] as? String, "ios")
    }

    func testAnEntryIsReadAsStoredUnderItsDocumentId() {
        let entry = FormerPersonLink.entry(id: "op-1", data: ["id": "another", "linkedUserId": "U-1", "dayRate": 200])
        XCTAssertEqual(entry["id"] as? String, "op-1")
        XCTAssertEqual(entry["linkedUserId"] as? String, "U-1")
        XCTAssertEqual(entry.count, 2, "no pay and no other field goes to the script")
    }

    func testTheWords() {
        XCTAssertEqual(FormerPersonLink.title, "This email belonged to a former person")
        XCTAssertEqual(FormerPersonLink.linkLabel, "Link their old records")
        XCTAssertEqual(FormerPersonLink.skipLabel, "Keep separate")
        XCTAssertEqual(
            FormerPersonLink.message([jane]),
            "TEST Jane used this email before they were deleted. Link their old bookings, leave and history to this person?"
        )
    }

    /// The website's order: the person is saved, the old ids are linked, then the email goes out.
    func testTheLinkComesAfterThePersonAndBeforeTheEmail() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Project Planner/FirebaseBackend.swift"), encoding: .utf8)
        let saved = try XCTUnwrap(source.range(of: "try await saveUser(newUser)"))
        let linked = try XCTUnwrap(source.range(of: "await afterPersonSaved?(userId)"))
        let email = try XCTUnwrap(source.range(of: "lastInviteEmailProblem = await sendInvitationEmail("))
        XCTAssertLessThan(saved.lowerBound, linked.lowerBound)
        XCTAssertLessThan(linked.lowerBound, email.lowerBound)
    }
}
