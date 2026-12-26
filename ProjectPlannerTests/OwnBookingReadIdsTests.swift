import XCTest
@testable import Project_Planner

/// RULEBOOK 1.170.0 §17: the ids a person's own booking queries ask for (`ownReadIdsForAccount`). In a company that is not
/// their home company the security rules refuse the ids they had before, and one refused id refuses the whole query.
@MainActor
final class OwnBookingReadIdsTests: XCTestCase {
    private var pat: AppUser {
        var user = AppUser(id: "TEST-pat", email: "pat@site.test", organizationId: "TEST-A", role: .operative, permissions: UserPermissions(operativeMode: true))
        user.formerUserIds = ["TEST-old"]
        user.sameEmailUserIds = ["TEST-twin"]
        return user
    }

    private func signedIn(home: String?, _ check: () throws -> Void) rethrows {
        JobAccessContext.updateOperatives([])
        JobAccessContext.updateOwnAccount(pat, homeOrganizationId: home)
        defer { JobAccessContext.updateOwnAccount(nil) }
        try check()
    }

    /// At home nothing changes: the same ids as `ownBookingIds`.
    func testAtHomeTheIdsAreTheOnesTheAppShowsBookingsFor() throws {
        signedIn(home: "TEST-A") {
            for enforced in [true, false] {
                let ids = JobAccessContext.bookingReadIds(organizationId: "TEST-A", enforced: enforced) ?? []
                XCTAssertEqual(ids, ["TEST-old", "TEST-pat", "TEST-twin"])
                XCTAssertEqual(ids, JobAccessContext.ownBookingIds)
            }
        }
    }

    /// Working in another company, with own reads only: the rules there know Pat by the account id alone.
    func testInAnotherCompanyOnlyTheAccountIsAskedFor() throws {
        signedIn(home: "TEST-A") {
            XCTAssertEqual(JobAccessContext.bookingReadIds(organizationId: "TEST-B", enforced: true) ?? [], ["TEST-pat"])
        }
    }

    func testBeforeTheAccountIsKnownThereAreNoIds() {
        JobAccessContext.updateOwnAccount(nil)
        XCTAssertNil(JobAccessContext.bookingReadIds(organizationId: "TEST-A", enforced: true))
    }
}
