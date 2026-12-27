import XCTest
@testable import Project_Planner

/// The list of people follows this company's own list (`organizations/{orgId}.members`): the level of somebody whose
/// account names another company, or none, is on it, and the live query on people never returns them.
@MainActor
final class CompanyListRosterTests: XCTestCase {
    private let open = "TEST-org"

    private func list(_ members: [String: String], creator: String = "U-OWNER", organization: String = "TEST-org") -> UserStore.CompanyList {
        UserStore.CompanyList(organizationId: organization, members: members, creatorUserId: creator)
    }

    private func person(_ id: String, home: String?) -> AppUser {
        var user = AppUser(id: id, email: "\(id)@site.example", organizationId: home ?? open, role: .manager)
        user.storedOrganizationId = home
        user.accountNamesNoCompany = home == nil
        return user
    }

    func testWhatIsReadAgain() {
        let roster = [person("U-HERE", home: open), person("U-VISIT", home: "TEST-other"), person("U-NONE", home: nil)]
        let before = list(["U-HERE": "manager", "U-VISIT": "manager", "U-NONE": "manager"])
        func reads(_ next: UserStore.CompanyList) -> Bool { next.needsRoster(after: before, roster: roster) }
        XCTAssertFalse(reads(before), "another part of the company's document changed")
        XCTAssertTrue(reads(list(["U-HERE": "manager", "U-VISIT": "operative", "U-NONE": "manager"])), "a visitor's level")
        XCTAssertTrue(reads(list(["U-HERE": "manager", "U-VISIT": "manager", "U-NONE": "admin"])), "an account that names no company")
        XCTAssertTrue(reads(list(["U-HERE": "manager", "U-NONE": "manager"])), "a visitor left")
        XCTAssertTrue(reads(list(["U-HERE": "manager", "U-VISIT": "manager", "U-NONE": "manager", "U-NEW": "operative"])), "somebody joined")
        XCTAssertTrue(reads(list(before.members, creator: "U-HERE")), "Super Admin was passed on")
        XCTAssertFalse(reads(list(["U-HERE": "operative", "U-VISIT": "manager", "U-NONE": "manager"])), "their own account says it, live")
        XCTAssertFalse(reads(list(["U-VISIT": "admin"], organization: "TEST-other")), "another company was opened")
    }
}
