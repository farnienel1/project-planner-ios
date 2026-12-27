import XCTest
@testable import Project_Planner

/// Active or inactive belongs to the open company (1.191.0 §11): somebody whose own company is another one has it from their
/// membership here, else from this company's own entries for them, never from their account. Deactivate and Reactivate here
/// write those and not the account. Everybody else is exactly as their account says. Every answer comes from the packed script.
@MainActor
final class OpenCompanyActiveTests: XCTestCase {
    private let open = "TEST-OPEN"
    private let other = "TEST-OTHER"

    private func account(_ id: String, organizationId: String?, isActive: Bool) -> AppUser {
        var data: [String: Any] = [
            "email": "\(id.lowercased())@x.test", "firstName": id, "surname": "Lee", "role": "operative",
            "isActive": isActive, "passwordSet": true, "operativeMode": true, "permissions": ["operativeMode": true],
        ]
        if let organizationId { data["organizationId"] = organizationId }
        return FirebaseBackend.parseAppUserDocument(userId: id, data: data)
    }

    private func here(_ user: AppUser, membership: [String: Any]?, staffRows: [[String: Any]] = []) -> AppUser {
        user.asOpenCompanyHasThem(
            organizationId: open, homeOrganizationId: user.storedOrganizationId, membership: membership,
            membersRole: "operative", creatorUserId: "TEST-FOUNDER", staffRows: staffRows
        )
    }

    /// Two entries that are Sam's (one linked, one on the email), one of Sam's that is off already, and Ann's.
    private func staff(samIsOn: Bool = true) -> CompanyStaffHere {
        CompanyStaffHere(
            rows: [
                ["collection": "operatives", "id": "R-MAIL", "data": ["email": "test-sam@x.test", "isActive": samIsOn] as [String: Any]],
                ["collection": "managers", "id": "R-LINK", "data": ["email": "", "linkedUserId": "TEST-SAM", "isActive": samIsOn] as [String: Any]],
                ["collection": "operatives", "id": "R-OFF", "data": ["email": "given@x.test", "isActive": false] as [String: Any]],
                ["collection": "operatives", "id": "R-ANN", "data": ["email": "test-ann@x.test", "isActive": true] as [String: Any]],
            ],
            users: [LinkedRosterRowContext.profileDocument(account("TEST-ANN", organizationId: open, isActive: true))],
            emailClaims: ["test-sam@x.test": "TEST-SAM", "given@x.test": "TEST-SAM", "test-ann@x.test": "TEST-ANN"]
        )
    }

    private func rowsHere(of user: AppUser, _ staff: CompanyStaffHere) -> [[String: Any]] {
        CanonicalBusinessEngine.ownStaffRows(organizationId: open, user: LinkedRosterRowContext.profileDocument(user), staff: staff)
    }

    func testActiveInOneCompanyAndInactiveInTheOther() {
        let offAtHome = here(account("TEST-SAM", organizationId: other, isActive: false), membership: ["role": "operative", "accountActive": true])
        XCTAssertTrue(offAtHome.isActive, "turned off in their own company only")
        XCTAssertEqual(offAtHome.rosterSegment, .active)
        let offHere = here(account("TEST-SAM", organizationId: other, isActive: true), membership: ["role": "operative", "accountActive": false])
        XCTAssertFalse(offHere.isActive, "turned off here only")
        XCTAssertEqual(offHere.rosterSegment, .inactive)
        XCTAssertFalse(here(account("TEST-SAM", organizationId: other, isActive: true), membership: ["role": "operative", "isActive": false]).isActive,
                       "as older versions wrote it")
        XCTAssertTrue(here(account("TEST-SAM", organizationId: other, isActive: false), membership: ["role": "operative"]).isActive,
                      "a membership that does not say it is active")
    }

    /// A manager may not read somebody else's membership: this company's own entries say it.
    func testWithoutTheMembershipThisCompanysOwnEntriesSayIt() {
        let sam = account("TEST-SAM", organizationId: other, isActive: false)
        XCTAssertEqual(rowsHere(of: sam, staff()).compactMap { $0["id"] as? String }, ["R-LINK", "R-MAIL", "R-OFF"])
        func shown(_ staff: CompanyStaffHere, _ user: AppUser) -> Bool {
            here(user, membership: nil, staffRows: rowsHere(of: user, staff).compactMap { $0["data"] as? [String: Any] }).isActive
        }
        XCTAssertTrue(shown(staff(), sam), "off in their own company, on here")
        XCTAssertFalse(shown(staff(samIsOn: false), account("TEST-SAM", organizationId: other, isActive: true)), "none is on here")
        XCTAssertTrue(shown(CompanyStaffHere(), sam), "no entry here")
        XCTAssertEqual(rowsHere(of: sam, CompanyStaffHere()).count, 0)
    }

    func testEverybodyWithOneCompanyIsAsTheirAccountSays() {
        for isActive in [true, false] {
            for organizationId in [open, nil] {
                let user = account("TEST-ANN", organizationId: organizationId, isActive: isActive)
                XCTAssertEqual(here(user, membership: ["role": "operative", "accountActive": !isActive], staffRows: [["isActive": !isActive]]), user)
                XCTAssertEqual(here(user, membership: nil), user)
            }
        }
    }

    /// Off: the membership here and the entries that were on, with a note of which. On again: those, and no others.
    func testDeactivateAndReactivateHereWriteThisCompanysRecordsOnly() throws {
        let sam = LinkedRosterRowContext.profileDocument(account("TEST-SAM", organizationId: other, isActive: true))
        let writes = CanonicalBusinessEngine.userActiveWrites(
            organizationId: open, personId: "TEST-SAM", email: "test-sam@x.test", personOrganizationId: other, isActive: false,
            roster: [["id": "TEST-SAM", "email": "test-sam@x.test", "organizationId": other]]
        )
        XCTAssertEqual(writes.map(\.path), ["users/TEST-SAM/orgMemberships/TEST-OPEN"], "never the account")

        func plan(_ staff: CompanyStaffHere, membership: [String: Any], isActive: Bool, home: String) throws -> StaffRowsActiveWrites {
            try XCTUnwrap(CanonicalBusinessEngine.staffRowsActiveWrites(
                organizationId: open, homeOrganizationId: home, user: sam, staff: staff, membership: membership, isActive: isActive, level: "operative"
            ))
        }
        let off = try plan(staff(), membership: ["accountActive": true], isActive: false, home: other)
        XCTAssertEqual(off, StaffRowsActiveWrites(
            entries: [.init(collection: "managers", id: "R-LINK", isActive: false), .init(collection: "operatives", id: "R-MAIL", isActive: false)],
            membershipSet: ["entriesTurnedOff": ["managers/R-LINK", "operatives/R-MAIL"]],
            membershipRemove: []
        ))
        let on = try plan(staff(samIsOn: false), membership: ["accountActive": false, "entriesTurnedOff": ["managers/R-LINK", "operatives/R-MAIL"]],
                          isActive: true, home: other)
        XCTAssertEqual(on, StaffRowsActiveWrites(
            entries: [.init(collection: "managers", id: "R-LINK", isActive: true), .init(collection: "operatives", id: "R-MAIL", isActive: true)],
            membershipSet: [:],
            membershipRemove: ["entriesTurnedOff"]
        ))
        XCTAssertEqual(try plan(staff(), membership: [:], isActive: false, home: open), StaffRowsActiveWrites(entries: [], membershipSet: [:], membershipRemove: []))
    }

    func testAMembershipThatOnlySaysWhenItWasWrittenIsTheSame() {
        let read: [String: Any] = ["role": "manager", "accountActive": true, "permissions": ["projects": true], "updatedAt": 1]
        var next = read
        next["updatedAt"] = 2
        XCTAssertEqual(UserStore.membershipContent(next), UserStore.membershipContent(read))
        next["permissions"] = ["projects": false]
        XCTAssertNotEqual(UserStore.membershipContent(next), UserStore.membershipContent(read))
        var off = read
        off["accountActive"] = false
        XCTAssertNotEqual(UserStore.membershipContent(off), UserStore.membershipContent(read))
        XCTAssertNotEqual(UserStore.membershipContent([:]), UserStore.membershipContent(read), "taken away")
    }

    func testTheListReadsItAndDeactivateWritesItThisWay() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        func declaration(_ marker: String, in path: String) throws -> Substring {
            let text = try String(contentsOf: root.appendingPathComponent("Project Planner/\(path)"), encoding: .utf8)
            return try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: marker, in: text), marker)
        }
        let load = try declaration("    func getOrganizationUsers(organizationId: String", in: "FirebaseBackend.swift")
        XCTAssertTrue(load.contains("staffRows: memberships[userId] == nil ? staffRowsHere("))
        let change = try declaration("func updateUserActiveStatus(", in: "Core/UserStore.swift")
        XCTAssertTrue(change.contains("addStatusHere("))
        XCTAssertTrue(change.contains("if actorIsAdmin, !isOfAnotherCompany, parts.count == 4 { memberships.append("))
        let status = try declaration("    func addStatusHere(", in: "Core/FirebaseBackend+OrganizationMembership.swift")
        XCTAssertFalse(status.contains("setData("), "a membership is never created")
        XCTAssertFalse(status.contains("\"users\""), "the account is not written")
        let sync = try declaration("    func syncActiveOperativesWithUserAccounts(", in: "Core/UserStore.swift")
        XCTAssertTrue(sync.contains("for user in Self.usersCopiedOntoTheirRow(organizationUsers, organizationId: organizationId) {"))
        XCTAssertFalse(sync.contains("in organizationUsers "), "nobody else")
    }

    /// The copy after launch puts the account's trade, pay and status on the person's row here: never the account of
    /// somebody whose own company is another one.
    func testTheCopyAfterLaunchLeavesTheRowOfSomebodyOfAnotherCompanyAlone() {
        let ann = account("TEST-ANN", organizationId: open, isActive: true)
        let nia = account("TEST-NIA", organizationId: nil, isActive: true)
        let away = account("TEST-OFF", organizationId: open, isActive: false)
        var sam = here(account("TEST-SAM", organizationId: other, isActive: true), membership: ["role": "operative", "accountActive": true])
        sam.tradeTypePreset = "Electrician"
        XCTAssertTrue(sam.isActive && sam.permissions.operativeMode, "an active operative here")
        XCTAssertEqual(UserStore.usersCopiedOntoTheirRow([ann, sam, nia, away], organizationId: open).map(\.id), ["TEST-ANN", "TEST-NIA"])
        XCTAssertEqual(UserStore.usersCopiedOntoTheirRow([sam], organizationId: other).map(\.id), ["TEST-SAM"], "in their own company, as before")
    }
}
