import XCTest
@testable import Project_Planner

/// Owner list point 172: linking a deleted person's old records when somebody is added with their email, as on the website.
/// Expected values were checked in node against the packed scripts of rulebook 1.190.0 (no `formerPersonLinkSaves`: nothing
/// is offered or linked) and 1.196.1.
@MainActor
final class Point172FormerPersonLinkTests: XCTestCase {
    private let jane: [String: Any] = [
        "id": "u-old", "displayName": "TEST Jane", "email": "jane@site.test", "personIds": ["u-old", "op-1", "op-2"],
        "deletedAtMs": 1,
    ]

    /// The packed script has `formerPersonLinkSaves` (1.196.1).
    private var has: Bool { FormerPersonLink.leavesOutColleaguesEntries }

    private func link(roster: [[String: Any]] = [], operatives: [[String: Any]] = []) -> [String]? {
        FormerPersonLink.saves(
            personId: "u-new", formerPeople: [jane], people: FormerLinkPeople(roster: roster, operatives: operatives),
            actorUserId: "u-admin"
        )?.flatMap { $0.ids }
    }

    private func offered(roster: [[String: Any]], operatives: [[String: Any]]? = nil) -> Int {
        FormerPersonLink.offered(email: " JANE@site.test ", formerPeople: [jane], roster: roster, operatives: operatives).count
    }

    /// A script older than 1.196.1 gives no saves, and one older than 1.192.0 would link a colleague's Operatives entry:
    /// then nobody is offered at all.
    func testNothingIsOfferedWhileTheScriptWouldLinkAColleaguesEntry() {
        let ids = link(operatives: [["id": "op-1", "email": "sam@site.test"], ["id": "op-2", "email": "sam@site.test"]])
        XCTAssertEqual(ids, has ? ["u-old"] : nil)
        XCTAssertEqual(offered(roster: []), has ? 1 : 0)
        XCTAssertEqual(
            FormerPersonLink.offered(email: "somebody@site.test", formerPeople: [jane], roster: [], operatives: []).count, 0
        )
    }

    func testAnIdSomebodyGoesByNowIsNeitherOfferedNorLinked() {
        let sam: [String: Any] = ["id": "u-sam", "email": "sam@site.test", "formerUserIds": ["u-old", "op-1", "op-2"]]
        XCTAssertEqual(offered(roster: [sam]), 0)
        XCTAssertEqual(link(roster: [sam]), has ? [] : nil)
        XCTAssertEqual(
            link(roster: [["id": "u-sam", "email": "sam@site.test", "formerUserIds": ["op-1"]]]), has ? ["u-old", "op-2"] : nil
        )
    }

    func testNothingIsLinkedWhenThePeopleCouldNotBeRead() {
        let saves = FormerPersonLink.saves(personId: "u-new", formerPeople: [jane], people: nil, actorUserId: "u-admin")
        XCTAssertEqual(saves?.count, has ? 0 : nil)
    }

    /// The security rules of 1.196.1 accept at most five ids a save.
    func testTheScriptGivesAtMostFiveIdsASave() {
        var many = jane
        let ids = ["u-old"] + (1...11).map { "op-\($0)" }
        many["personIds"] = ids
        let saves = FormerPersonLink.saves(
            personId: "u-new", formerPeople: [many], people: FormerLinkPeople(roster: [], operatives: []), actorUserId: "u-admin"
        )
        XCTAssertEqual(saves?.map { $0.ids.count }, has ? [5, 5, 2] : nil)
        XCTAssertEqual(saves?.flatMap { $0.ids }, has ? ids : nil, "every id once")
        for save in saves ?? [] {
            XCTAssertEqual(save.set["updatedBy"] as? String, "u-admin")
            XCTAssertEqual(save.set["updatedFrom"] as? String, "ios")
        }
    }

    func testARefusedSaveStopsTheOnesAfterIt() async throws {
        struct Refused: Error {}
        let saves: [FormerPersonLink.Save] = [(["a"], [:]), (["b"], [:]), (["c"], [:])]
        var tried: [[String]] = []
        try await FormerPersonLink.make(saves) { tried.append($0.ids) }
        XCTAssertEqual(tried, [["a"], ["b"], ["c"]])

        tried = []
        do {
            try await FormerPersonLink.make(saves) { save in
                tried.append(save.ids)
                if save.ids == ["b"] { throw Refused() }
            }
            XCTFail("the refusal is told")
        } catch {
            XCTAssertTrue(error is Refused)
        }
        XCTAssertEqual(tried, [["a"], ["b"]])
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
        let saved = try XCTUnwrap(source.range(of: "batch.setData(personFields, forDocument:"))
        let linked = try XCTUnwrap(source.range(of: "await afterPersonSaved?(userId)"))
        let email = try XCTUnwrap(source.range(of: "lastInviteEmailProblem = await sendInvitationEmail("))
        XCTAssertLessThan(saved.lowerBound, linked.lowerBound)
        XCTAssertLessThan(linked.lowerBound, email.lowerBound)
    }
}
