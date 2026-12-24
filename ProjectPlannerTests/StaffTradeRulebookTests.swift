import XCTest
@testable import Project_Planner

/// RULEBOOK §11: the trade on Edit user (`editUserTradeError`, 1.146.0) and on an invitation (`inviteTradeFields`, 1.160.0).
final class StaffTradeRulebookTests: XCTestCase {
    func testEditUserRefusesOnlyATradeThatWasChangedAndIsNotComplete() {
        let refusal = "Please choose a trade type. If you select Other, enter the trade name."
        XCTAssertEqual(CanonicalBusinessEngine.editUserTradeError(before: ("Electrician", nil), after: ("Other", " ")), refusal)
        XCTAssertEqual(CanonicalBusinessEngine.editUserTradeError(before: ("Electrician", nil), after: ("", "")), refusal)
        XCTAssertNil(CanonicalBusinessEngine.editUserTradeError(before: ("Electrician", nil), after: ("Other", "Tiler")))
        XCTAssertNil(CanonicalBusinessEngine.editUserTradeError(before: (nil, nil), after: ("", "")), "stored with none, not touched")
        XCTAssertNil(CanonicalBusinessEngine.editUserTradeError(before: ("Other", nil), after: ("Other", "")), "not touched")
    }

    func testAnAdminInvitationSavesNoTrade() {
        XCTAssertFalse(CanonicalBusinessEngine.inviteNeedsTrade(.admin))
        XCTAssertTrue(CanonicalBusinessEngine.inviteNeedsTrade(.manager))
        XCTAssertTrue(CanonicalBusinessEngine.inviteNeedsTrade(.operative))
        let admin = CanonicalBusinessEngine.inviteTradeFields(.admin, preset: "Electrician", custom: "")
        XCTAssertNil(admin.preset)
        XCTAssertNil(admin.custom)
        let manager = CanonicalBusinessEngine.inviteTradeFields(.manager, preset: "Electrician", custom: "Tiler")
        XCTAssertEqual(manager.preset, "Electrician")
        XCTAssertNil(manager.custom, "the typed trade goes only with Other")
        XCTAssertEqual(CanonicalBusinessEngine.inviteTradeFields(.operative, preset: "Other", custom: " Tiler ").custom, "Tiler")
    }
}
