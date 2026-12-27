import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.190.0 §11 `resendInvitationPlan`: "Resend sign-up email" made a new invitation whenever it saw no open one: also
/// for somebody who had joined with an account from another company, and for a manager who cannot see an admin's open one. The
/// new one had no line manager, pay or trade.
@MainActor
final class ResendInvitationTests: XCTestCase {
    private typealias Row = ResendInvitation.Row
    private let made = Timestamp(date: Date(timeIntervalSince1970: 1_798_000_000))

    private func pending(_ more: [String: Any] = [:]) -> Row {
        Row(id: "TEST-PENDING", data: [
            "email": "sam@site.example", "firstName": "Sam", "surname": "Lee", "organizationId": "TEST-ORG", "createdAt": made,
            "passwordSet": false, "isActive": true, "permissions": ["operativeMode": true, "projects": true],
            "assignedManagerUserIds": ["TEST-ANN"], "payBasis": "day", "dayRate": 180, "tradeTypePreset": "Electrician",
        ].merging(more) { $1 })
    }

    private func invitation(_ id: String, used: Date?) -> Row {
        var data: [String: Any] = ["email": "sam@site.example", "role": "operative", "isUsed": used != nil, "createdAt": made]
        if let used { data["usedAt"] = Timestamp(date: used) }
        return Row(id: id, data: data)
    }

    private func plan(
        _ invitations: [Row] = [], seesAll: Bool = true, read: Bool = true, person: Row? = nil, accounts: [Row] = []
    ) throws -> ResendInvitation.Plan {
        try XCTUnwrap(ResendInvitation.plan(
            invitations: invitations, seesAll: seesAll, everythingRead: read, person: person, accounts: accounts,
            organizationId: "TEST-ORG", invitedBy: "ann@site.example", createdAt: made
        ))
    }

    private func refusal(_ plan: ResendInvitation.Plan) -> String? {
        if case .refuse(let message) = plan { return message }
        return nil
    }

    func testTheOpenOneGoesOutAgain() throws {
        guard case .resend(let id) = try plan([invitation("TEST-OPEN", used: nil)], seesAll: false, read: false, person: pending()) else {
            return XCTFail("an open invitation needs nothing else")
        }
        XCTAssertEqual(id, "TEST-OPEN")
    }

    func testANewOneHasWhatIsStoredOnThePendingPerson() throws {
        guard case .create(let fields) = try plan(person: pending()) else { return XCTFail("none is open") }
        XCTAssertEqual(fields["email"] as? String, "sam@site.example")
        XCTAssertEqual(fields["organizationId"] as? String, "TEST-ORG")
        XCTAssertEqual(fields["invitedBy"] as? String, "ann@site.example")
        XCTAssertEqual(fields["assignedManagerUserIds"] as? [String], ["TEST-ANN"])
        XCTAssertEqual((fields["dayRate"] as? NSNumber)?.doubleValue, 180)
        XCTAssertEqual(fields["tradeTypePreset"] as? String, "Electrician")
        XCTAssertEqual(fields["createdAt"] as? Timestamp, made)
        XCTAssertEqual(fields["isUsed"] as? Bool, false)
        XCTAssertNoThrow(try InvitationDocument.requireAllowed(fields, inviterIsAdmin: false), "an operative's")
    }

    func testNobodyGetsASecondOne() throws {
        // Joined with an account from another company, which stands beside the pending row.
        let account = Row(id: "TEST-ACCOUNT", data: [
            "email": "sam@site.example", "firstName": "Sam", "surname": "Lee", "organizationId": "OTHER-ORG", "passwordSet": true, "isActive": true,
        ])
        let joined = "This person has already signed up, so they do not need another invitation."
        XCTAssertEqual(refusal(try plan(person: pending(), accounts: [account])), joined)
        XCTAssertEqual(refusal(try plan([invitation("TEST-USED", used: made.dateValue().addingTimeInterval(60))], person: pending())), joined)
        XCTAssertEqual(
            refusal(try plan(seesAll: false, person: pending())),
            "You can only see the invitations you sent. Somebody else may have sent one that still works, so ask an admin to send it again."
        )
        XCTAssertNotNil(refusal(try plan(read: false, person: pending())), "a read was refused: nobody can say")
        XCTAssertEqual(
            refusal(try plan()), "This person is no longer in your company, so no email was sent. Add them again to invite them."
        )
        XCTAssertEqual(ResendInvitation.failureText(ResendInvitation.Refused(message: joined)), "❌ \(joined)")
    }

    func testOnlyTheMembersNotKnownWithAnotherEmailAreRead() {
        XCTAssertEqual(
            ResendInvitation.membersToRead(
                ["A", "B", "C", "D"], found: ["A"], roster: [("B", "bo@site.example"), ("C", " Sam@site.example")], email: "sam@site.example"
            ),
            ["C", "D"]
        )
        XCTAssertNotEqual(ResendInvitation.newInvitationMessage("unknown"), ResendInvitation.newInvitationMessage("notSaved"))
    }
}
