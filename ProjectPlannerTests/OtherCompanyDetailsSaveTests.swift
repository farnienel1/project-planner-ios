import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.195.0 §11 on iOS: what is saved of somebody whose own company is another one. Their details go on this
/// company's record of them (`memberDetailsWrites`) and their switches on their membership here
/// (`orgMembershipWriteFields`), never on their account. For everybody else each save is what it was. Expected values
/// were checked in node against the packed `canonical-business.js`.
@MainActor
final class OtherCompanyDetailsSaveTests: XCTestCase {
    private let open = "TEST-open"

    override func setUp() {
        super.setUp()
        OtherCompanyDetails.held = HeldMemberDetails(organizationId: open)
        OtherCompanyDetails.held.answered([], fromCache: false, remembered: nil, offline: false)
    }

    override func tearDown() {
        OtherCompanyDetails.held = HeldMemberDetails()
        super.tearDown()
    }

    private func person(home: String?) -> AppUser {
        var user = LogicFixtures.selfEmployedUser(id: "U-VIS", email: "visitor@site.example")
        user.organizationId = open
        user.storedOrganizationId = home
        user.mobileNumber = "07 ACCOUNT"
        return OtherCompanyDetails.lay(user, organizationId: open, home: home)
    }

    private func split(_ payload: [String: Any], home: String? = "TEST-B", writer: String = "U-ADM", isAdmin: Bool = true) throws -> MemberDetailsSplit {
        try XCTUnwrap(CanonicalBusinessEngine.memberDetailsWrites(
            organizationId: open, homeOrganizationId: home, userId: "U-VIS", payload: payload,
            writerUserId: writer, writerIsAdmin: isAdmin
        ))
    }

    // MARK: Where a detail goes

    func testADetailGoesOnThisCompanysRecordAndNoneOnTheAccount() throws {
        let trade = try split(["tradeTypePreset": "Joiner", "tradeTypeCustom": FieldValue.delete(), "updatedAt": Timestamp(date: Date())])
        XCTAssertTrue(trade.account.isEmpty, "the account is not written, its metadata neither")
        XCTAssertEqual(trade.record?.path, "organizations/\(open)/memberDetails/U-VIS")
        XCTAssertEqual(trade.record?.fields["tradeTypePreset"] as? String, "Joiner")
        XCTAssertTrue(trade.record?.fields["tradeTypeCustom"] is FieldValue)
        XCTAssertEqual(trade.record?.fields["updatedBy"] as? String, "U-ADM")
        XCTAssertEqual(trade.record?.fields["updatedFrom"] as? String, "ios")

        for payload in [["annualLeaveDaysPerYear": 12.0], ["employmentStartDate": "2026-05-01"], ["annualLeaveEnabled": true],
                        ["timesheetsEnabled": false], ["mobileNumber": "07 HERE"]] as [[String: Any]] {
            let write = try split(payload)
            XCTAssertTrue(write.account.isEmpty)
            XCTAssertNotNil(write.record?.fields[payload.keys.first ?? ""])
            XCTAssertEqual(write.refused, [])
        }
        let named = try split(["firstName": "TEST-Jo", "mobileNumber": "07 HERE"])
        XCTAssertEqual(named.account.keys.sorted(), ["firstName"])
        XCTAssertNil(named.record?.fields["firstName"])
    }

    func testOnlyAnAdminOrThePersonsOwnThree() throws {
        XCTAssertEqual(try split(["tradeTypePreset": "Joiner"], writer: "U-MGR", isAdmin: false).refused, ["tradeTypePreset"])
        XCTAssertNil(try split(["tradeTypePreset": "Joiner"], writer: "U-MGR", isAdmin: false).record)
        let photo = try split(["profilePhotoURL": "https://photo.example/here", "profilePhotoUpdatedAt": FieldValue.serverTimestamp()], writer: "U-VIS", isAdmin: false)
        XCTAssertEqual(photo.refused, [])
        XCTAssertTrue(photo.record?.fields["profilePhotoUpdatedAt"] is FieldValue)
        XCTAssertEqual(try split(["annualLeaveEnabled": true], writer: "U-VIS", isAdmin: false).refused, ["annualLeaveEnabled"])
    }

    func testASaveOfAColleagueIsAsItWas() throws {
        let write = try split(["mobileNumber": "07 NEW", "tradeTypeCustom": FieldValue.delete(), "updatedAt": Timestamp(date: Date())], home: open)
        XCTAssertNil(write.record)
        XCTAssertEqual(write.refused, [])
        XCTAssertEqual(write.account.keys.sorted(), ["mobileNumber", "tradeTypeCustom", "updatedAt"])
        XCTAssertTrue(write.account["tradeTypeCustom"] is FieldValue)
        XCTAssertTrue(write.account["updatedAt"] is Timestamp)
    }

    /// Every partial save of a detail in `FirebaseBackend` asks where it goes.
    func testEveryWriterOfADetailAsks() throws {
        let backend = try source("Project Planner/FirebaseBackend.swift")
        for marker in ["func patchOwnUserTimesheetsEnabled(", "func updateAnnualLeaveEntitlement(", "func updateEmploymentStartDate(",
                       "func updateAnnualLeaveEnabled(", "func updateUserProfilePhotoURL(", "func updateUserStaffTradeMetadata("] {
            let save = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: marker, in: backend), marker)
            XCTAssertTrue(save.contains("updateUserFields("), marker)
            XCTAssertFalse(save.contains(".updateData("), marker)
        }
        let identity = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "func patchUserIdentity(", in: backend))
        XCTAssertTrue(identity.contains("memberDetailsRoute("))
    }

    /// The boxes of Edit user wait for the record, and a changed number is asked about before the first write.
    func testEditUserWaitsForTheDetails() throws {
        let editor = try source("Project Planner/Views/ManageUsersView.swift")
        XCTAssertEqual(editor.components(separatedBy: ".disabled(displayedUser.detailsNotReadHere)").count, 3, "mobile and trade")
        let entitlement = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "private var shouldShowAnnualLeaveEntitlementSection: Bool {", in: editor))
        XCTAssertTrue(entitlement.contains("!displayedUser.detailsNotReadHere"))
        let blocking = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "private var editUserSaveBlockingMessage: String? {", in: editor))
        XCTAssertTrue(blocking.contains("displayedUser.detailsHereError"))
        let save = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "private func runPersistUserEdits(", in: editor))
        let asked = try XCTUnwrap(save.range(of: "(mobileChanged ? [\"mobileNumber\"] : [])) {"))
        let firstWrite = try XCTUnwrap(save.range(of: "await userStore.updateUserPermissions("))
        XCTAssertLessThan(asked.lowerBound, firstWrite.lowerBound)
    }

    /// A company opened in the middle of a save: what was typed for the first one is refused, never put into the next one or on
    /// the account (where the person's own company would read it).
    func testASaveStaysInTheCompanyItBeganIn() throws {
        let backend = FirebaseBackend()
        XCTAssertNil(backend.currentOrganization)
        XCTAssertNil(try backend.memberDetailsSplit(userId: "U-VIS", homeOrganizationId: open, payload: ["employmentStartDate": "2026-05-01"]))
        PersonSave.$organizationId.withValue(open) { () -> Void in
            XCTAssertThrowsError(
                try backend.memberDetailsSplit(userId: "U-VIS", homeOrganizationId: open, payload: ["employmentStartDate": "2026-05-01"])
            ) { XCTAssertTrue($0 is PersonSave.OtherCompanyOpened) }
        }
        XCTAssertNil(PersonSave.organizationId)
        XCTAssertNoThrow(try backend.checkPersonSaveCompany(), "any other save asks nothing")
        let writers = try source("Project Planner/FirebaseBackend.swift")
        for marker in ["private func commitProfileWithPayHistory(", "func nameEditPlan("] {
            let save = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: marker, in: writers), marker)
            XCTAssertTrue(save.contains("try checkPersonSaveCompany()"), marker)
        }

        let editor = try source("Project Planner/Views/ManageUsersView.swift")
        XCTAssertEqual(editor.components(separatedBy: "await runPersistUserEdits(").count - 1, 2)
        XCTAssertEqual(editor.components(separatedBy: "await PersonSave.$organizationId.withValue(").count - 1, 2, "both ways into the save")
        let store = try source("Project Planner/Core/UserStore.swift")
        let photo = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "func updateUserProfilePhoto(for", in: store))
        XCTAssertTrue(photo.contains("PersonSave.$organizationId.withValue(orgId)"))
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: Switches

    func testAChangedSwitchGoesOnTheMembershipHere() {
        var shown = UserPermissions()
        shown.manager = true
        shown.materials = false
        shown.projects = true
        func next(_ stored: [String: Any]?, here: RulebookPermissionLevel? = nil) -> [String: Any] {
            OrgMembershipSwitches.next(stored: stored, changed: ["materials"], shown: shown, level: .manager, levelHere: here, isActive: true)
        }
        let held = next(["role": "manager", "permissions": ["materials": true]])
        XCTAssertEqual(held["permissions"] as? [String: Bool], ["materials": false], "only the change")
        XCTAssertNil(held["role"])

        let noneHeld = next(["role": "manager"])["permissions"] as? [String: Bool]
        XCTAssertEqual(noneHeld?.count, UserPermissions.rulebookFields.count, "every one as shown, the first time")
        XCTAssertEqual(noneHeld?["projects"], true)

        XCTAssertEqual(next(["role": "member"], here: .manager)["role"] as? String, "manager")
        let nobodySays = next(["role": "member"])
        XCTAssertNil(nobodySays["role"])
        XCTAssertEqual(nobodySays["permissions"] as? [String: Bool], ["materials": false])

        let missing = next(nil)
        XCTAssertEqual(missing["role"] as? String, "manager")
        XCTAssertEqual(missing["accountActive"] as? Bool, true)
        XCTAssertEqual((missing["permissions"] as? [String: Bool])?.count, UserPermissions.rulebookFields.count)
    }

    func testASaveOfSwitchesLeavesTheAccountAlone() throws {
        let store = try source("Project Planner/Core/UserStore.swift")
        let save = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "func updateUserPermissions(", in: store))
        let here = try XCTUnwrap(save.range(of: "saveSwitchesHere("))
        let account = try XCTUnwrap(save.range(of: "patchChangedUserPermissions("))
        XCTAssertTrue(save[here.upperBound..<account.lowerBound].contains("} else {"), "one or the other")
        XCTAssertTrue(save.contains("let changesAccountType = !isSelfSave && !savesHere && ("))
    }

    // MARK: Annual leave

    func testLeaveGoesByTheTypeOfThisCompany() throws {
        func employment(home: String, profile: [String: Any]?, read: Bool = true) throws -> AnnualLeaveEmployment? {
            try XCTUnwrap(CanonicalBusinessEngine.annualLeaveEmploymentInput(
                person: ["employmentType": "paye"], payProfileFields: profile, privatePay: false, payProfileRead: read,
                organizationId: open, homeOrganizationId: home
            ))
        }
        XCTAssertNil(try employment(home: "TEST-B", profile: nil), "no type chosen here: the whole year counts")
        XCTAssertNil(try employment(home: "TEST-B", profile: nil, read: false))
        XCTAssertEqual(try employment(home: "TEST-B", profile: ["employmentType": "self_employed"])?.employmentType, "self_employed")
        XCTAssertEqual(try employment(home: open, profile: nil)?.employmentType, "paye", "a colleague: as before")
    }

    func testNoLeaveFigureBeforeTheDetailsAreRead() {
        OtherCompanyDetails.held = HeldMemberDetails(organizationId: open)
        let unread = person(home: "TEST-B")
        XCTAssertFalse(AnnualLeaveEmploymentModel().employment(for: unread, backend: FirebaseBackend()).ready)
        XCTAssertNil(unread.detailsHereError, "still being read")
        OtherCompanyDetails.held.stopped(refused: false)
        XCTAssertEqual(person(home: "TEST-B").detailsHereError, CanonicalBusinessEngine.memberDetailsNotLoadedMessage)
        XCTAssertNil(person(home: open).detailsHereError)
    }

    func testUnusedLeaveCarriesOverAsThisCompanySays() {
        XCTAssertEqual(CanonicalBusinessEngine.memberLeaveCarriesOver(stored: nil, companyDefault: true), true)
        XCTAssertEqual(CanonicalBusinessEngine.memberLeaveCarriesOver(stored: false, companyDefault: true), false)
        XCTAssertEqual(CanonicalBusinessEngine.memberLeaveCarriesOver(stored: nil, companyDefault: nil), false)
    }

    // MARK: What was typed when they were invited

    private let invitation: [String: Any] = [
        "organizationId": "TEST-open", "mobileNumber": "07 INVITED", "annualLeaveEnabled": true, "annualLeaveDaysPerYear": 31,
        "timesheetsEnabled": false, "role": "operative", "dayRate": 150,
    ]

    private func details(record: [String: Any], invitation: [String: Any]? = nil) throws -> InvitationDetails {
        try XCTUnwrap(InvitationDetails(
            invitation: invitation ?? self.invitation, record: record, of: person(home: "TEST-B"), organizationId: open
        ))
    }

    func testWhatWasTypedAtTheInvitationIsFilledIn() throws {
        let found = try details(record: [:])
        XCTAssertEqual(found.fields.keys.sorted(), ["annualLeaveDaysPerYear", "annualLeaveEnabled", "mobileNumber", "timesheetsEnabled"], "no pay, no level")
        XCTAssertNil(found.stored.mobileNumber)
        XCTAssertEqual(found.filledIn.mobileNumber, "07 INVITED")
        XCTAssertEqual(found.filledIn.annualLeaveDaysPerYear, 31)
        XCTAssertFalse(found.filledIn.timesheetsEnabled)

        // The mobile was saved by its own save, the days were changed on the page: the rest is what Save still writes.
        var page = found.filledIn
        page.annualLeaveDaysPerYear = 20
        let left = found.left(changedOnPage: page.fields(differingFrom: found.filledIn), saved: ["mobileNumber", "annualLeaveDaysPerYear"])
        XCTAssertEqual(left.keys.sorted(), ["annualLeaveEnabled", "timesheetsEnabled"])
    }

    func testAskedAgainAtSaveKeepsWhatSomebodyElseSet() throws {
        let byAnAdmin = try details(record: ["annualLeaveDaysPerYear": 15])
        XCTAssertTrue(byAnAdmin.fields.isEmpty)
        XCTAssertEqual(byAnAdmin.filledIn, byAnAdmin.stored)
        XCTAssertEqual(byAnAdmin.stored.annualLeaveDaysPerYear, 15)

        let byThePerson = try details(record: ["mobileNumber": "07 THEIRS"])
        XCTAssertEqual(byThePerson.filledIn.mobileNumber, "07 THEIRS")
        XCTAssertNil(byThePerson.unsaved["mobileNumber"])
        XCTAssertEqual(byThePerson.filledIn.annualLeaveDaysPerYear, 31)

        var elsewhere = invitation
        elsewhere["organizationId"] = "TEST-C"
        XCTAssertTrue(try details(record: [:], invitation: elsewhere).fields.isEmpty, "never another company's invitation")
    }

    func testTheMessageIsTheRulebooks() {
        XCTAssertEqual(
            CanonicalBusinessEngine.constant("MEMBER_DETAILS_FROM_INVITATION_MESSAGE", as: String.self),
            CanonicalBusinessEngine.memberDetailsFromInvitationMessage
        )
    }
}
