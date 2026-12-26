import XCTest
@testable import Project_Planner

/// RULEBOOK 1.179.0 §11 `userDeleteRefusal` `other_company`: somebody whose own company is another one is never deleted
/// here, and that is said before anything is deleted.
@MainActor
final class DeletePersonOfAnotherCompanyTests: XCTestCase {
    private let admin = AppUser(id: "U-ADMIN", email: "a@site.example", organizationId: "TEST-org", role: .admin,
                                permissions: UserPermissions(adminAccess: true))
    private let sam = AppUser(id: "U-SAM", email: "s@site.example", organizationId: "TEST-org", role: .operative, firstName: "Sam",
                              permissions: UserPermissions(operativeMode: true))

    private func refusal(home: String?) -> String? {
        UserStore.userDeleteRefusalMessage(
            targetUser: sam, actingUser: admin, homeOrganizationId: home,
            options: ["roster": [[String: Any]](), "organizationId": "TEST-org", "creatorUserId": NSNull(), "actorManagesOperatives": false]
        )
    }

    func testOnlyTheirOwnCompanyDeletesThem() {
        XCTAssertEqual(refusal(home: "TEST-other"), "Sam's account belongs to another company, so it can only be deleted there.")
        XCTAssertNil(refusal(home: "TEST-org"))
        XCTAssertNil(refusal(home: nil), "not known here: the delete reads the account and asks again")
    }

    /// The account is read and the question asked again before the first thing is deleted.
    func testAskedAgainBeforeAnythingIsDeleted() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Core/UserStore.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let deletes = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "func deleteUser(_ user: AppUser, bookingStore:", in: source))
        let asked = try XCTUnwrap(deletes.range(of: "homeOrganizationId: organizationIdFromFirestore(storedUser[\"organizationId\"])"))
        let run = try XCTUnwrap(deletes.range(of: "UserDeleteRun.start("))
        XCTAssertLessThan(asked.lowerBound, run.lowerBound)
        XCTAssertTrue(source.contains("\"organizationId\": organization?.firestoreDocumentId ?? NSNull(),"))
    }
}
