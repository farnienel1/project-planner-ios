import XCTest
@testable import Project_Planner

/// Point 95 (owner 26 Dec): two accounts of one company on one email are one person, and every app keeps the same one,
/// the rulebook's `rosterPeople` (admin, signed in, newest change, active, `rosterDocumentRank`, lower id). The iPhone
/// had an order of its own (signed in and active, then a readable trade, then the lower id by letter case).
@MainActor
final class KeptAccountPerEmailTests: XCTestCase {
    private let email = "same@example.test"
    private let older = Date(timeIntervalSince1970: 1_760_000_000)
    private let newer = Date(timeIntervalSince1970: 1_790_000_000)

    private func account(
        _ id: String,
        role: UserRole = .manager,
        permissions: UserPermissions = UserPermissions(manager: true),
        named: Bool = true,
        signedIn: Bool = true,
        active: Bool = true,
        changed: Date? = nil,
        trade: String? = nil
    ) -> AppUser {
        var user = AppUser(
            id: id,
            email: email,
            organizationId: "TEST-org",
            role: role,
            firstName: named ? "Test" : "",
            surname: named ? id : "",
            isActive: active,
            passwordSet: signedIn,
            permissions: permissions,
            tradeTypePreset: trade
        )
        user.documentUpdatedAt = changed
        return user
    }

    private func admin(_ id: String, signedIn: Bool = true) -> AppUser {
        account(id, role: .admin, permissions: UserPermissions(adminAccess: true), signedIn: signedIn)
    }

    /// The account kept, whichever of the two is read first.
    private func kept(_ a: AppUser, _ b: AppUser, line: UInt = #line) -> String? {
        let one = StaffEmailIdentity.KeptAccounts([a, b]).account(sharing: email)?.id
        let other = StaffEmailIdentity.KeptAccounts([b, a]).account(sharing: email)?.id
        XCTAssertEqual(one, other, "the order they are read in decides nothing", line: line)
        return one
    }

    // MARK: Each difference between the two orders

    func testTheAdminAccountIsKeptBeforeTheOneThatHasBeenSignedInTo() {
        let pendingAdmin = admin("TEST-b-admin", signedIn: false)
        let signedIn = account("TEST-a-login")
        XCTAssertEqual(StaffEmailIdentity.preferredUser([pendingAdmin, signedIn])?.id, "TEST-a-login", "the iPhone's old answer")
        XCTAssertEqual(kept(pendingAdmin, signedIn), "TEST-b-admin")
    }

    func testTheNewestChangeIsKeptOfTwoSignedInAccounts() {
        let old = account("TEST-a", changed: older)
        let new = account("TEST-b", changed: newer)
        XCTAssertEqual(StaffEmailIdentity.preferredUser([old, new])?.id, "TEST-a", "the iPhone's old answer")
        XCTAssertEqual(kept(old, new), "TEST-b")
    }

    func testAnAccountDeactivatedLastIsKeptAndStaysInactive() {
        let active = account("TEST-a", active: true, changed: older)
        let deactivated = account("TEST-b", active: false, changed: newer)
        XCTAssertEqual(StaffEmailIdentity.preferredUser([active, deactivated])?.id, "TEST-a", "the iPhone's old answer")
        XCTAssertEqual(kept(active, deactivated), "TEST-b")
    }

    func testATradeDecidesNothingAndIsStillShown() {
        let plain = account("TEST-a")
        let electrician = account("TEST-b", trade: "Electrician")
        XCTAssertEqual(StaffEmailIdentity.preferredUser([plain, electrician])?.id, "TEST-b", "the iPhone's old answer")
        XCTAssertEqual(kept(plain, electrician), "TEST-a")
        let person = StaffEmailIdentity.KeptAccounts([plain, electrician]).account(sharing: email)
        XCTAssertEqual(StaffEmailIdentity.reportTrade(for: person), "Electrician", "carried onto the kept account, as on the people list")
        XCTAssertEqual(person?.sameEmailUserIds, ["TEST-b"])
    }

    func testAnAccountWithANameIsKeptBeforeOneWithout() {
        let nameless = account("TEST-a", named: false)
        let named = account("TEST-b")
        XCTAssertEqual(StaffEmailIdentity.preferredUser([nameless, named])?.id, "TEST-a", "the iPhone's old answer")
        XCTAssertEqual(kept(nameless, named), "TEST-b")
    }

    func testTheLowerIdIsReadWithoutLetterCase() {
        let upper = account("TEST-Z")
        let lower = account("TEST-a")
        XCTAssertEqual(StaffEmailIdentity.preferredUser([upper, lower])?.id, "TEST-Z", "the iPhone's old answer")
        XCTAssertEqual(kept(upper, lower), "TEST-a")
    }

    // MARK: The same answer as the rulebook

    func testEveryPairKeepsTheAccountRosterPeopleKeeps() throws {
        let shapes = [
            admin("TEST-1"),
            admin("TEST-2", signedIn: false),
            account("TEST-3", changed: older),
            account("TEST-4", changed: newer, trade: "Electrician"),
            account("TEST-5", active: false, changed: newer),
            account("TEST-6", signedIn: false, changed: newer, trade: "Electrician"),
            account("TEST-7", role: .operative, permissions: UserPermissions(operativeMode: true), named: false),
            account("test-8", role: .operative, permissions: UserPermissions(operativeMode: true), signedIn: false, active: false),
        ]
        for a in shapes {
            for b in shapes where a.id != b.id {
                let documents: [[String: Any]] = [a, b].map { user in
                    [
                        "id": user.id,
                        "email": user.email,
                        "passwordSet": user.passwordSet,
                        "isActive": user.isActive,
                        "firstName": user.firstName,
                        "surname": user.surname,
                        "admin": user.isRosterAdmin,
                        "listed": true,
                        "updatedAtMs": user.documentUpdatedAt.map { $0.timeIntervalSince1970 * 1000 } ?? NSNull(),
                    ]
                }
                let people = try XCTUnwrap(CanonicalBusinessEngine.rosterPeople(documents)).people
                XCTAssertEqual(people.count, 1)
                XCTAssertEqual(
                    StaffEmailIdentity.KeptAccounts([a, b]).account(sharing: email)?.id,
                    people.first?["id"] as? String,
                    "\(a.id) and \(b.id)"
                )
            }
        }
    }

    // MARK: Nobody is dropped; one question per list

    func testPeopleWithNoEmailAndPeopleAloneOnTheirsStay() {
        var ghost = account("TEST-ghost", signedIn: false)
        ghost.email = ""
        ghost.isGhost = true
        var blank = account("TEST-blank")
        blank.email = "  "
        var alone = account("TEST-alone")
        alone.email = "alone@example.test"
        let users = [ghost, account("TEST-a", changed: older), blank, account("TEST-b", changed: newer), alone]
        let accounts = StaffEmailIdentity.KeptAccounts(users)
        XCTAssertEqual(accounts.onePerEmail(users).map(\.id), ["TEST-ghost", "TEST-b", "TEST-blank", "TEST-alone"])
        XCTAssertEqual(accounts.account(sharing: " Alone@Example.test ")?.id, "TEST-alone")
        XCTAssertNil(accounts.account(sharing: ""), "a blank email is nobody's")
        XCTAssertNil(accounts.account(sharing: nil))
    }

    func testAScriptThatDoesNotAnswerKeepsTheOldOrder() {
        let users = [admin("TEST-b-admin", signedIn: false), account("TEST-a-login")]
        let accounts = StaffEmailIdentity.KeptAccounts(users, fold: { _ in nil })
        XCTAssertEqual(accounts.account(sharing: email)?.id, "TEST-a-login")
        XCTAssertEqual(accounts.onePerEmail(users).map(\.id), users.map(\.id), "nobody is dropped")
    }

    func testTheScriptIsAskedOncePerListAndNotForAFoldedRoster() {
        var asked: [[String]] = []
        let fold: StaffEmailIdentity.KeptAccounts.Fold = { users in
            asked.append(users.map(\.id))
            return FirebaseBackend.rosterPeopleFold(users)?.users
        }
        var alone = account("TEST-alone")
        alone.email = "alone@example.test"
        let accounts = StaffEmailIdentity.KeptAccounts([account("TEST-a"), alone, account("TEST-b")], fold: fold)
        for _ in 0..<5 { _ = accounts.account(sharing: email) }
        XCTAssertEqual(asked, [["TEST-a", "TEST-b"]], "one question, with the shared email's accounts only")
        _ = StaffEmailIdentity.KeptAccounts([account("TEST-a"), alone], fold: fold)
        XCTAssertEqual(asked.count, 1, "a folded roster asks nothing")
    }

    // MARK: The two places that chose for themselves

    func testTheJobWeekShowsTheKeptAccountAndItsLevel() throws {
        let invited = account("TEST-a-invite", signedIn: false, changed: newer)
        let login = account(
            "TEST-b-login", role: .operative, permissions: UserPermissions(operativeMode: true), changed: older
        )
        let rows = ScheduleWeekGrid.staffRows(
            operativeIds: [], userIds: ["TEST-a-invite"], operatives: [], users: [invited, login]
        )
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(row.id, "TEST-b-login")
        XCTAssertEqual(row.role, .operative, "the signed-in account's level, not the unused manager invitation's")
        XCTAssertTrue(row.userIds.contains("TEST-a-invite"), "the booking stays on the row")
    }

    func testTheWeeklyReportListsThePersonUnderTheKeptAccount() throws {
        let users = [account("TEST-a", changed: older), account("TEST-b", changed: newer)]
        let built = WeeklyReportPayInputs.build(WeeklyReportPayInputs.Sources(
            users: users,
            bookingNameUsers: users,
            operatives: [],
            bookings: [],
            managerBookings: [],
            projects: [],
            smallWorks: [],
            history: .empty,
            organization: [:],
            startDayKey: "2026-11-02",
            endDayKey: "2026-11-15",
            viewer: nil,
            currency: "GBP",
            roleLabel: { _ in "Manager" }
        ))
        XCTAssertEqual(Array(built.people.keys), ["TEST-b"])
        let ids = try XCTUnwrap(built.people["TEST-b"]).ids
        XCTAssertTrue(ids.contains("TEST-a"), "days under the other account still count for them")
    }
}
