import XCTest
@testable import Project_Planner

/// Owner list point 171: Add user takes a day or an hourly rate, as the website. Expected values were checked in node
/// against the packed script.
@MainActor
final class Point171InviteHourlyRateTests: XCTestCase {
    func testAnHourlyInviteStoresTheHourlyRateAlone() throws {
        let rate = try XCTUnwrap(FirebaseBackend.inviteHourlyRateFields(18.5))
        XCTAssertEqual(Set(rate.keys), ["payBasis", "hourlyRate"])
        XCTAssertEqual(rate["payBasis"] as? String, "hourly")
        XCTAssertEqual(rate["hourlyRate"] as? Double, 18.5)
        XCTAssertNil(FirebaseBackend.inviteHourlyRateFields(nil), "a day-rate invite is saved as before")
    }

    func testTheInvitationKeepsTheHourlyRate() throws {
        var data: [String: Any] = [
            "email": "test.person@site.test", "organizationId": "org-test", "invitedBy": "user-test",
            "firstName": "TEST-First", "surname": "TEST-Last", "permissions": ["operativeMode": true],
        ]
        data.merge(try XCTUnwrap(FirebaseBackend.inviteHourlyRateFields(18.5))) { _, new in new }
        let fields = try XCTUnwrap(CanonicalBusinessEngine.invitationCreateFields(data, createdAt: Date()))
        XCTAssertEqual(fields["payBasis"] as? String, "hourly")
        XCTAssertEqual((fields["hourlyRate"] as? NSNumber)?.doubleValue, 18.5)
        XCTAssertNil(fields["dayRate"])
    }

    func testASelfEmployedPersonNeedsTheRateThatWasChosen() {
        XCTAssertNil(PayRateRequiredRulebook.error(employmentType: .selfEmployed, payBasis: "hourly", amount: 18.5))
        XCTAssertNotNil(PayRateRequiredRulebook.error(employmentType: .selfEmployed, payBasis: "hourly", amount: 0))
        XCTAssertNotNil(PayRateRequiredRulebook.error(employmentType: .selfEmployed, payBasis: "hourly", amount: nil))
    }
}
