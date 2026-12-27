import XCTest
@testable import Project_Planner

/// Edit user writes what the person at the screen changed since the page was opened, never what a colleague saved
/// meanwhile (rulebook §1 "Never re-save what you didn't change").
@MainActor
final class EditUserOpenedCopyTests: XCTestCase {
    private func person(mobile: String?, email: String = "sam@site.example", first: String = "Sam") -> AppUser {
        var user = AppUser(id: "U-1", email: email, organizationId: "TEST-org", role: .operative)
        user.firstName = first
        user.surname = "Hill"
        user.mobileNumber = mobile
        return user
    }

    /// Opened with 111. A colleague saves 222 and a new email; here only the first name is changed.
    func testABoxLeftAloneKeepsWhatAColleagueSaved() {
        let opened = UserIdentityDraft(person(mobile: "111"))
        let stored = UserIdentityDraft(person(mobile: "222", email: "new@site.example"))
        var typed = opened
        XCTAssertEqual(typed, opened, "nothing typed is no change, whatever the list says now")
        typed.firstName = "Samuel"
        let sent = typed.applied(since: opened, onto: stored)
        XCTAssertEqual(sent.firstName, "Samuel")
        XCTAssertEqual(sent.surname, "Hill")
        XCTAssertEqual(sent.email, "new@site.example")
        XCTAssertEqual(sent.mobile, "222")
    }

    func testABoxChangedHereWins() {
        let opened = UserIdentityDraft(person(mobile: "111"))
        let stored = UserIdentityDraft(person(mobile: "222"))
        let cleared = UserIdentityDraft(firstName: " Sam ", surname: "Hill", email: "SAM@site.example", mobile: " ")
        let sent = cleared.applied(since: opened, onto: stored)
        XCTAssertEqual(sent.mobile, "", "taken off here")
        XCTAssertEqual(sent.firstName, "Sam", "spaces and capitals of an email are no change")
        XCTAssertEqual(sent.email, "sam@site.example")
        var saved = person(mobile: "111")
        cleared.fill(&saved)
        XCTAssertEqual(UserIdentityDraft(saved), cleared, "after the save the boxes are what is stored")
    }

    /// A box changed and changed back is no change: what differs when Save is pressed is sent, not what was touched.
    func testChangedAndChangedBackIsNotSent() {
        let opened = UserIdentityDraft(person(mobile: "111"))
        let stored = UserIdentityDraft(person(mobile: "222"))
        var typed = opened
        typed.mobile = "333"
        typed.mobile = "111"
        XCTAssertEqual(typed, opened, "Save is off again")
        typed.firstName = "Samuel"
        XCTAssertEqual(typed.applied(since: opened, onto: stored).mobile, "222", "the colleague's number stays")
        var none = UserPermissions(manager: true)
        let baseline = none
        none.projects.toggle()
        none.projects.toggle()
        var theirs = baseline
        theirs.projects.toggle()
        XCTAssertEqual(UserPermissionsDraftMerge.applyingEdits(from: baseline, to: none, onto: theirs), theirs)
    }

    func testTheRateKeepsItsBasis() {
        var hourly = person(mobile: nil)
        hourly.payBasis = "hourly"
        hourly.hourlyRate = 20
        UserStore.applyRate(25, to: &hourly)
        XCTAssertEqual(hourly.hourlyRate, 25)
        XCTAssertNil(hourly.dayRate)
    }

    /// Every box is compared with the copy it was filled from, on the button and in the save.
    func testEveryBoxIsComparedWithTheOpenedCopy() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Views/ManageUsersView.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        func body(_ start: String) throws -> String {
            String(try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: start, in: source), start))
        }
        let seed = try body("private func syncEditUserDraftsFromStore() {")
        for line in ["openedUser = u", "isActive = u.isActive", "tradePresetRaw = u.tradeTypePreset", "employmentStartDateDraft = u.employmentStartDate"] {
            XCTAssertTrue(seed.contains(line), line)
        }
        for start in [
            "private var identityDirty: Bool {", "private var annualLeaveAccessDirty: Bool {", "private var employmentStartDateDirty: Bool {",
        ] {
            let dirty = try body(start)
            XCTAssertTrue(dirty.contains("openedUser"), start)
            XCTAssertFalse(dirty.contains("rosterRow") || dirty.contains("displayedUser"), start)
        }
        let button = try body("private var hasChanges: Bool {")
        XCTAssertTrue(button.contains("isActive != openedUser.isActive"))
        XCTAssertTrue(button.contains("permissions != permissionsBaseline"))
        XCTAssertTrue(button.contains("from: openedUser"))
        let save = try body("private func runPersistUserEdits(")
        for line in [
            "let activeChanged = isActive != opened.isActive", "let origP = opened.tradeTypePreset",
            "selectedLineManagerUserIds, from: opened,", "hasNoLineManagerDraft != opened.hasNoLineManager",
            "typed.applied(since: UserIdentityDraft(opened), onto: UserIdentityDraft(displayedUser))",
        ] {
            XCTAssertTrue(save.contains(line), line)
        }
        XCTAssertFalse(save.contains("isActive != subjectUser.isActive"))
        XCTAssertTrue(try body("private var payBaselineUser: AppUser {").contains("payDraftSeed ?? openedUser"))
    }
}
