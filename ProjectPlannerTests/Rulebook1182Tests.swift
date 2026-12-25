import XCTest
@testable import Project_Planner

/// RULEBOOK 1.182.0 on iOS (web hand-off notes v1.182.0, points 2 and 3). Expected values were checked in node against the
/// packed `canonical-business.js`; the rules' own samples run in `DailyOverviewDayContractTests`.
@MainActor
final class Rulebook1182Tests: XCTestCase {
    private let open = "TEST-open"

    private func user(_ id: String, email: String, manager: Bool = false) -> AppUser {
        AppUser(
            id: id, email: email, organizationId: open, role: manager ? .manager : .operative,
            firstName: "TEST-\(id)", surname: "Lee", passwordSet: true,
            permissions: UserPermissions(manager: manager, operativeMode: !manager)
        )
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: 2. Where a notice opens (P830)

    /// The screen a tap on a row of the notifications list asks for.
    private func opened(
        _ type: AppNotification.NotificationType, relatedKey: String? = nil, about person: String? = nil,
        name: Notification.Name = .mainMenuOpenSurface
    ) -> [String: Any]? {
        var received: [[String: Any]] = []
        let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { note in
            received.append(note.userInfo as? [String: Any] ?? [:])
        }
        defer { NotificationCenter.default.removeObserver(token) }
        let row = AppNotification(
            organizationId: open, type: type, title: "TEST", message: "TEST", userId: "TEST-ben", relatedKey: relatedKey,
            deepLinkUserId: person
        )
        NotificationDeepLink.route(
            userInfo: NotificationDeepLink.userInfo(for: row),
            user: user("TEST-ben", email: "ben@site.example", manager: true)
        )
        XCTAssertLessThanOrEqual(received.count, 1)
        return received.first
    }

    func testARowCarriesThePersonItNamesAndNeverWhoGetsIt() {
        var row = AppNotification(organizationId: open, type: .lineManagerPeerUpdate, title: "T", message: "M", userId: "TEST-ben")
        XCTAssertNil(NotificationDeepLink.userInfo(for: row)[NotificationDeepLink.userIdKey])
        row.deepLinkUserId = "TEST-sam"
        XCTAssertEqual(NotificationDeepLink.userInfo(for: row)[NotificationDeepLink.userIdKey] as? String, "TEST-sam")
    }

    /// "Line manager update": about a signed timesheet it opens that person's sheet, or the list when it names nobody;
    /// about leave it opens Annual leave.
    func testALineManagerUpdateOpensWhatItIsAbout() {
        let named = opened(.lineManagerPeerUpdate, about: "TEST-sam")
        XCTAssertEqual(named?["timesheetSurface"] as? String, "teamSigned")
        XCTAssertEqual(named?["targetUserId"] as? String, "TEST-sam")
        let unnamed = opened(.lineManagerPeerUpdate)
        XCTAssertEqual(unnamed?["timesheetSurface"] as? String, "teamSigned")
        XCTAssertNil(unnamed?["targetUserId"], "the person who got the notice is not who it is about")
        XCTAssertEqual(
            opened(.lineManagerPeerUpdate, relatedKey: "TEST-HOLIDAY", name: NSNotification.Name("openHoliday"))?["showRequests"] as? Bool,
            false
        )
    }

    /// Every screen of one person opens the list, or the notifications, when the row names nobody.
    func testARowThatNamesNobodyOpensTheList() {
        let awaiting = opened(.timesheetPendingManagerSignoff)
        XCTAssertEqual(awaiting?["timesheetSurface"] as? String, "teamAwaiting")
        XCTAssertNil(awaiting?["targetUserId"])
        XCTAssertEqual(opened(.overtimeRequestSubmitted)?["route"] as? String, MainMenuSurfaceRoute.notifications.rawValue)
        XCTAssertEqual(opened(.overtimeRequestSubmitted, about: "TEST-sam")?["targetUserId"] as? String, "TEST-sam")
    }

    // MARK: 3. Deleting a person who shares an email (P812)

    private func deletedPaths(claim: String?, accounts: [String]?) throws -> [String] {
        let input = UserStore.userDeleteInput(
            organizationId: open, user: user("U-KIM", email: "Shared@site.example"), actorUserId: "U-ADMIN", roster: [],
            bookings: [], managerSiteBookings: [], operativeRows: [], managerRows: [], invitations: [],
            actorManagesOperatives: false, members: nil, emailClaimUserId: claim, accountIds: accounts
        )
        let steps = try XCTUnwrap(CanonicalBusinessEngine.callJSON("userDeleteWrites", arguments: [input]) as? [[String: Any]])
        return steps.flatMap { ($0["writes"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String } }
    }

    func testTheClaimOfSomebodyElseOnTheAddressStays() throws {
        let claim = "organizations/\(open)/userEmails/shared@site.example"
        let everyone = ["U-ADMIN", "U-SAM", "U-KIM"]
        XCTAssertFalse(try deletedPaths(claim: "U-SAM", accounts: everyone).contains(claim), "Sam still has the address")
        XCTAssertFalse(try deletedPaths(claim: "U-SAM", accounts: nil).contains(claim), "without the list it stays")
        XCTAssertTrue(try deletedPaths(claim: "U-KIM", accounts: everyone).contains(claim))
        XCTAssertTrue(try deletedPaths(claim: "U-GONE", accounts: everyone).contains(claim), "an account the company does not have")
        XCTAssertTrue(try deletedPaths(claim: nil, accounts: everyone).contains(claim), "nobody's: as before")
    }

    func testWhoseTheAddressIsIsReadFromItsClaim() async throws {
        var asked: [String] = []
        func claim(_ email: String, _ stored: [String: Any]?) async throws -> String? {
            try await UserStore.emailClaimUserId(organizationId: open, email: email) { path in
                asked.append(path)
                return stored
            }
        }
        let named = try await claim(" Shared@Site.example ", ["userId": " U-SAM "])
        XCTAssertEqual(named, "U-SAM")
        XCTAssertEqual(asked, ["organizations/\(open)/userEmails/shared@site.example"])
        for empty in [nil, [:], ["userId": ""], ["userId": 4]] as [[String: Any]?] {
            let nobody = try await claim("shared@site.example", empty)
            XCTAssertNil(nobody)
        }
        asked = []
        let withoutEmail = try await claim("", ["userId": "U-SAM"])
        XCTAssertNil(withoutEmail)
        XCTAssertEqual(asked, [], "a person without an email has no claim to read")
    }

    /// A claim that cannot be read stops the delete with the rulebook's words, before the first write.
    func testAnUnreadClaimDeletesNothing() async throws {
        do {
            _ = try await UserStore.emailClaimUserId(organizationId: open, email: "a@site.example") { _ in throw URLError(.notConnectedToInternet) }
            XCTFail("the read failed")
        } catch {}
        XCTAssertEqual(
            CanonicalBusinessEngine.userDeleteEmailUnreadMessage,
            CanonicalBusinessEngine.constant("USER_DELETE_EMAIL_UNREAD_MESSAGE", as: String.self)
        )
        let store = try source("Project Planner/Core/UserStore.swift")
        let read = try XCTUnwrap(store.range(of: "errorMessage = CanonicalBusinessEngine.userDeleteEmailUnreadMessage\n                        return nil"))
        let plan = try XCTUnwrap(store.range(of: "callJSON(\"userDeleteWrites\""))
        XCTAssertLessThan(read.lowerBound, plan.lowerBound)
        XCTAssertTrue(store.contains("accountIds: accountIds(organizationId: organizationId)"))
    }

    /// The whole list of accounts, never the roster with one row per email.
    func testTheAccountIdsAreEveryDocumentOfTheOpenCompany() {
        let store = UserStore()
        store.organizationUsers = [user("U-KIM", email: "shared@site.example")]
        XCTAssertNil(store.accountIds(organizationId: open), "the documents were not read yet")
        store.applyRosterDocumentsForTesting(
            [user("U-KIM", email: "shared@site.example"), user("U-SAM", email: "shared@site.example")], organizationId: open
        )
        XCTAssertEqual(store.accountIds(organizationId: open), ["U-KIM", "U-SAM"])
        XCTAssertNil(store.accountIds(organizationId: "TEST-other"))
    }
}
