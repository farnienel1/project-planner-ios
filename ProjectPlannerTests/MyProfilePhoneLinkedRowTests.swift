//
//  MyProfilePhoneLinkedRowTests.swift
//  Checklist 1.213 (owner 8 Dec: a phone number field on iPhone My Profile) and RULEBOOK 1.113.0–1.113.3 §11, §16 (web
//  `linkedRosterRow.test.ts`): the saved profile phone is copied onto the person's own Operatives row only. Every answer
//  comes from the packed script through `CanonicalBusinessEngine` (`linkedRosterRowFor`, `linkedRosterRowProfileFields`,
//  `personPhone`, `LINKED_ROW_SELF_FIELDS`); Swift only builds the inputs.
//

import XCTest
@testable import Project_Planner

@MainActor
final class MyProfilePhoneLinkedRowTests: XCTestCase {
    private let org = "org-1213"

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func source(_ path: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
    }

    private func person(
        _ id: String = "uid-jo",
        email: String = "jo@example.test",
        mobile: String? = "07700 900222",
        storedOrg: String? = nil,
        ghost: Bool = false,
        passwordSet: Bool = true
    ) -> AppUser {
        var user = AppUser(id: id, email: email, organizationId: org, role: .operative, firstName: "TEST-Jo", surname: "Nel",
                           passwordSet: passwordSet)
        user.storedOrganizationId = storedOrg ?? org
        user.isGhost = ghost
        user.mobileNumber = mobile
        user.permissions.operativeMode = true
        user.payBasis = "day"
        user.dayRate = 180
        return user
    }

    private func storedRow(phone: String? = "07700 900111", email: String = "jo@example.test") -> [String: Any] {
        var row: [String: Any] = [
            "firstName": "TEST-Jo",
            "lastName": "Nel",
            "name": "TEST-Jo Nel",
            "email": email,
            "isActive": true,
            "payBasis": "day",
            "dayRate": 180,
        ]
        if let phone { row["phone"] = phone }
        return row
    }

    private func rowDoc(_ id: String, email: String, linkedUserId: String? = nil, isActive: Bool = true) -> [String: Any] {
        ["id": id, "data": ["id": id, "email": email, "linkedUserId": linkedUserId.map { $0 as Any } ?? NSNull(), "isActive": isActive] as [String: Any]]
    }

    private func find(
        _ user: AppUser,
        rows: [[String: Any]],
        users: [AppUser]? = nil,
        claims: [String: String]? = nil,
        actor: RulebookLinkedRosterRowActor,
        signedInEmail: String? = nil,
        previousEmail: String? = nil
    ) -> RulebookLinkedRosterRowAnswer {
        CanonicalBusinessEngine.linkedRosterRowFor(
            organizationId: org,
            user: LinkedRosterRowContext.profileDocument(user),
            rows: rows,
            users: (users ?? [user]).map(LinkedRosterRowContext.profileDocument),
            emailClaims: claims,
            actor: actor,
            signedInEmail: signedInEmail,
            previousEmail: previousEmail
        )
    }

    private func fields(_ user: AppUser, row: [String: Any], actor: RulebookLinkedRosterRowActor, privatePay: Bool = false) throws -> RulebookLinkedRosterRowWrite {
        let data = try XCTUnwrap(LinkedRosterRowContext.profileDocument(user)["data"] as? [String: Any])
        return try XCTUnwrap(CanonicalBusinessEngine.linkedRosterRowProfileFields(user: data, row: row, actor: actor, privatePay: privatePay))
    }

    // MARK: - The script

    func testThePackedScriptExportsTheLinkedRowRules() {
        let names = CanonicalBusinessEngine.exportNames()
        for name in ["linkedRosterRowFor", "linkedRosterRowProfileFields", "personPhone", "LINKED_ROW_SELF_FIELDS"] {
            XCTAssertTrue(names.contains(name), name)
        }
        XCTAssertEqual(CanonicalBusinessEngine.linkedRowSelfFields?.contains("phone"), true)
    }

    // MARK: - Which row (`linkedRosterRowFor`)

    func testASelfSaveFindsTheRowOnTheSignedInEmail() {
        let jo = person()
        let rows = [rowDoc("R-jo", email: "Jo@example.test"), rowDoc("R-other", email: "other@example.test")]
        XCTAssertEqual(find(jo, rows: rows, actor: .selfSave, signedInEmail: "jo@example.test"), .row("R-jo"))
    }

    func testASelfSaveNeverTakesARowOnAnotherEmailEvenWhenLinked() {
        // The rules let a person write only the row on their own signed-in email.
        let jo = person()
        let rows = [rowDoc("R-linked", email: "old@example.test", linkedUserId: "uid-jo")]
        XCTAssertEqual(find(jo, rows: rows, actor: .selfSave, signedInEmail: "jo@example.test"), .none)
        XCTAssertEqual(find(jo, rows: rows, actor: .staff), .row("R-linked"), "staff find it by the stored link")
    }

    func testARowAnotherAccountClaimedIsNeverTaken() {
        let jo = person()
        let rows = [rowDoc("R-shared", email: "jo@example.test")]
        XCTAssertEqual(
            find(jo, rows: rows, claims: ["jo@example.test": "uid-someone-else"], actor: .selfSave, signedInEmail: "jo@example.test"),
            .none
        )
        XCTAssertEqual(find(jo, rows: rows, claims: ["jo@example.test": "uid-someone-else"], actor: .staff), .none)
        XCTAssertEqual(
            find(jo, rows: rows, claims: ["jo@example.test": "uid-jo"], actor: .selfSave, signedInEmail: "jo@example.test"),
            .row("R-shared"),
            "the email claim (passed to the script as a Map) decides"
        )
    }

    /// RULEBOOK 1.161.0 §11 ("One preferred row"): several rows on the person's email give the active row, then the one
    /// with the most qualifications, then the lowest id, whatever the order of the list.
    func testSeveralRowsOnTheEmailGiveThePreferredRow() {
        let day = Date(timeIntervalSince1970: 1_790_000_000)
        func row(_ id: String, isActive: Bool = true, qualifications: [Qualification] = []) -> Operative {
            var operative = Operative(
                firstName: "TEST-Jo", lastName: "Nel", email: "jo@example.test", startDate: day,
                qualifications: qualifications, isActive: isActive, createdAt: day, updatedAt: day
            )
            operative.firestoreDocumentId = id
            return operative
        }
        func expect(_ id: String, _ rows: [Operative], line: UInt = #line) {
            for list in [rows, Array(rows.reversed())] {
                let documents = LinkedRosterRowContext.rowDocuments(list)
                XCTAssertEqual(
                    find(person(), rows: documents, actor: .selfSave, signedInEmail: "jo@example.test"), .row(id), line: line
                )
            }
        }
        let firstAid = Qualification(id: "Q-1", name: "First aid", createdAt: day, updatedAt: day)
        expect("R-b", [row("R-a", isActive: false, qualifications: [firstAid]), row("R-b")])
        expect("R-b", [row("R-a"), row("R-b", qualifications: [firstAid])])
        expect("R-a", [row("R-b"), row("R-a")])
    }

    func testNoRowMeansNothingIsWrittenNeverCreated() {
        XCTAssertEqual(find(person(), rows: [], actor: .selfSave, signedInEmail: "jo@example.test"), .none)
        XCTAssertEqual(find(person(), rows: [], actor: .staff), .none)
    }

    func testADeletedProfileGetsNoRow() {
        var deleted = person("uid-del", email: "", mobile: nil)
        deleted.firstName = "Deleted"
        deleted.surname = "User"
        let rows = [rowDoc("uid-del", email: "")]
        XCTAssertEqual(find(deleted, rows: rows, actor: .staff), .none)
        XCTAssertEqual(find(deleted, rows: rows, actor: .selfSave, signedInEmail: ""), .none)
    }

    func testAMemberHomedInAnotherCompanyIsFoundByStaffNotByTheEmailJoinOnASelfSave() {
        // As web: their users document names another organisation, so the row's account is not theirs here; staff fall
        // back to the unclaimed row on their email, a self save writes nothing.
        let visitor = person(storedOrg: "home-org")
        let rows = [rowDoc("R-v", email: "jo@example.test")]
        XCTAssertEqual(find(visitor, rows: rows, actor: .staff), .row("R-v"))
        XCTAssertEqual(find(visitor, rows: rows, actor: .selfSave, signedInEmail: "jo@example.test"), .none)
    }

    func testAStaffSaveFindsTheRowLinkedByIdWhoseEmailDiffersFromThePreviousEmail() {
        let jo = person(email: "new@example.test")
        let rows = [rowDoc("R-linked", email: "something-else@example.test", linkedUserId: "uid-jo")]
        XCTAssertEqual(find(jo, rows: rows, actor: .staff, previousEmail: "jo@example.test"), .row("R-linked"))
    }

    // MARK: - What is written (`linkedRosterRowProfileFields`)

    func testASelfSaveWritesThePhoneAndOnlyOwnRowFields() throws {
        var jo = person()
        jo.email = "elsewhere@example.test"
        jo.isActive = false
        jo.dayRate = 999
        let write = try fields(jo, row: storedRow(), actor: .selfSave)
        XCTAssertEqual(write.set["phone"] as? String, "07700 900222")
        let allowed = Set(try XCTUnwrap(CanonicalBusinessEngine.linkedRowSelfFields))
        for key in write.set.keys { XCTAssertTrue(allowed.contains(key), key) }
        for key in write.remove { XCTAssertTrue(allowed.contains(key), key) }
        XCTAssertNil(write.set["email"])
        XCTAssertNil(write.set["isActive"])
        XCTAssertNil(write.set["dayRate"])
    }

    func testAStaffSaveCopiesTheChangedPhone() throws {
        let write = try fields(person(), row: storedRow(), actor: .staff)
        XCTAssertEqual(write.set.keys.sorted(), ["phone"])
        XCTAssertEqual(write.set["phone"] as? String, "07700 900222")
        XCTAssertEqual(write.remove, [])
    }

    func testAnEmptyPhoneRemovesTheRowPhone() throws {
        for actor in [RulebookLinkedRosterRowActor.selfSave, .staff] {
            let write = try fields(person(mobile: nil), row: storedRow(), actor: actor)
            XCTAssertEqual(write.remove, ["phone"], actor.rawValue)
            XCTAssertNil(write.set["phone"], actor.rawValue)
        }
        XCTAssertTrue(try fields(person(mobile: nil), row: storedRow(phone: nil), actor: .selfSave).isEmpty, "a row with none is left alone")
    }

    func testAProfileAlreadyMatchingItsRowWritesNothing() throws {
        XCTAssertTrue(try fields(person(mobile: "07700 900111"), row: storedRow(), actor: .selfSave).isEmpty)
    }

    func testWithPrivatePayOnNoPayKeyIsWrittenOrRemoved() throws {
        var jo = person()
        jo.payBasis = "hourly"
        jo.dayRate = nil
        jo.hourlyRate = 25
        let write = try fields(jo, row: storedRow(), actor: .staff, privatePay: true)
        for key in ["payBasis", "dayRate", "hourlyRate"] {
            XCTAssertNil(write.set[key], key)
            XCTAssertFalse(write.remove.contains(key), key)
        }
        XCTAssertEqual(write.set["phone"] as? String, "07700 900222")
    }

    func testAGhostRowGetsNoEmailOrActiveFlag() throws {
        var ghost = person("ghost-1", email: "", ghost: true, passwordSet: false)
        ghost.isActive = false
        let write = try fields(ghost, row: storedRow(email: ""), actor: .staff)
        XCTAssertNil(write.set["email"])
        XCTAssertNil(write.set["isActive"])
    }

    func testPersonPhoneIsTheProfileFirstElseTheRow() {
        XCTAssertEqual(CanonicalBusinessEngine.personPhone(user: ["mobileNumber": " 07700 900222 "], row: ["phone": "07700 900111"]), "07700 900222")
        XCTAssertEqual(CanonicalBusinessEngine.personPhone(user: ["mobileNumber": ""], row: ["phone": "07700 900111"]), "07700 900111")
    }

    func testClaimEmailsAreTrimmedLowerCaseAndUnique() {
        XCTAssertEqual(LinkedRosterRowContext.claimEmails([" Jo@Example.test ", nil, "", "jo@example.test", "old@example.test"]),
                       ["jo@example.test", "old@example.test"])
    }

    // MARK: - Wiring

    func testMyProfileHasAnEditableMobileNumberSavedAsTheSelf() throws {
        let view = try source("Project Planner/Views/SettingsHubSupportViews.swift")
        XCTAssertTrue(view.contains("accessibilityIdentifier(\"settingsProfileDetail.mobileNumber\")"))
        XCTAssertTrue(view.contains("TextField(\"Add your mobile number\", text: $mobileDraft, prompt: mobilePrompt)"))
        XCTAssertTrue(view.contains("userStore.updateOwnMobileNumber("), "My Profile saves the phone only, as web My Profile")
        XCTAssertFalse(view.contains("userStore.updateUserIdentityProfile("), "no names, email, other documents or managers rows")
        XCTAssertTrue(view.contains(".accessibilityLabel(\"Mobile number\")"))
        XCTAssertTrue(view.contains(".scrollDismissesKeyboard(.interactively)"))
        XCTAssertFalse(view.contains("== \"Mobile number saved.\""), "the colour is not decided by the text")
    }

    func testARefusedOwnUsersDocumentFailsTheEditUserSaveBeforeAnyCopy() throws {
        let store = try source("Project Planner/Core/UserStore.swift")
        let start = try XCTUnwrap(store.range(of: "for id in [userId] + idsToPatch.filter"))
        let copy = try XCTUnwrap(store.range(of: "await copyProfileToLinkedOperativeRow(\n                    organizationId: firebaseBackend.currentOrganization"))
        let refusal = try XCTUnwrap(store.range(of: "if id == userId {", range: start.upperBound..<store.endIndex))
        XCTAssertLessThan(refusal.lowerBound, copy.lowerBound)
        let block = store[refusal.lowerBound..<copy.lowerBound]
        XCTAssertTrue(block.contains("return false"))
    }

    // MARK: - The store's copy (`UserStore.linkedRowCopy`, fake reads and write)

    private final class FakeFirestore {
        var claimEmailsAsked: [[String]] = []
        var claims: [String: String]? = nil
        var stored: [String: [String: Any]] = [:]
        var writes: [(String, RulebookLinkedRosterRowWrite)] = []
        var writeError: Error? = nil
        var givenHere: [String] = []
        var askedWhatIsGiven = 0

        var io: LinkedRowCopyIO {
            LinkedRowCopyIO(
                emailClaims: { _, emails in self.claimEmailsAsked.append(emails); return self.claims },
                storedRow: { _, rowId in self.stored[rowId] },
                write: { _, rowId, write in
                    if let error = self.writeError { throw error }
                    self.writes.append((rowId, write))
                },
                emailsGivenHere: { _, _ in self.askedWhatIsGiven += 1; return self.givenHere }
            )
        }
    }

    private func copy(
        _ saved: AppUser,
        roster: [AppUser]? = nil,
        rows: [[String: Any]],
        previousEmail: String? = "old@example.test",
        actor: RulebookLinkedRosterRowActor,
        signedInEmail: String? = " Jo@Example.test ",
        activeHere: Bool? = nil,
        previousMobile: String? = nil,
        homeOrganizationId: String? = nil,
        fake: FakeFirestore
    ) async -> LinkedRowCopyResult {
        await UserStore.linkedRowCopy(
            organizationId: org,
            saved: saved,
            roster: roster ?? [saved],
            rows: rows,
            previousEmail: previousEmail,
            actor: actor,
            signedInEmail: signedInEmail,
            privatePay: false,
            activeHere: activeHere,
            previousMobile: previousMobile,
            homeOrganizationId: homeOrganizationId,
            io: fake.io
        )
    }

    func testTheActorIsSelfOnlyForTheSignedInPerson() {
        XCTAssertEqual(UserStore.linkedRowActor(subjectUserId: "uid-jo", signedInUserId: "uid-jo"), .selfSave)
        XCTAssertEqual(UserStore.linkedRowActor(subjectUserId: "UID-JO", signedInUserId: "uid-jo"), .selfSave)
        XCTAssertEqual(UserStore.linkedRowActor(subjectUserId: "uid-jo", signedInUserId: "uid-admin"), .staff)
        XCTAssertEqual(UserStore.linkedRowActor(subjectUserId: "uid-jo", signedInUserId: nil), .staff)
    }

    func testASelfCopyWritesThePhoneOnTheSignedInEmailRow() async {
        let fake = FakeFirestore()
        fake.stored["R-jo"] = storedRow()
        let result = await copy(person(), rows: [rowDoc("R-jo", email: "jo@example.test")], actor: .selfSave, fake: fake)
        XCTAssertEqual(result, .written("R-jo"))
        XCTAssertEqual(fake.writes.count, 1)
        XCTAssertEqual(fake.writes.first?.1.set["phone"] as? String, "07700 900222")
        XCTAssertNil(result.errorMessage)
    }

    func testThePreviousEmailIsPassedOnlyOnAStaffSave() async {
        let selfFake = FakeFirestore()
        _ = await copy(person(), rows: [], actor: .selfSave, fake: selfFake)
        XCTAssertEqual(selfFake.claimEmailsAsked, [["jo@example.test"]], "signed-in and profile email, no previous email")

        let staffFake = FakeFirestore()
        _ = await copy(person(), rows: [], actor: .staff, fake: staffFake)
        XCTAssertEqual(staffFake.claimEmailsAsked, [["jo@example.test", "old@example.test"]], "no signed-in email for staff")

        // A staff save reaches the row whose id is the person's with their previous email; a self save never does.
        let rows = [rowDoc("uid-jo", email: "old@example.test")]
        let staff = FakeFirestore()
        staff.stored["uid-jo"] = storedRow(email: "old@example.test")
        let staffResult = await copy(person(), rows: rows, actor: .staff, fake: staff)
        XCTAssertEqual(staffResult, .written("uid-jo"))
        let me = FakeFirestore()
        me.stored["uid-jo"] = storedRow(email: "old@example.test")
        let answer1 = await copy(person(), rows: rows, actor: .selfSave, fake: me)
        XCTAssertEqual(answer1, .noRow)
        XCTAssertTrue(me.writes.isEmpty)
    }

    func testOnlyAPersonInOperativeModeIsCopied() async {
        var manager = person()
        manager.permissions.operativeMode = false
        let fake = FakeFirestore()
        fake.stored["R-jo"] = storedRow()
        let result = await copy(manager, rows: [rowDoc("R-jo", email: "jo@example.test")], actor: .selfSave, fake: fake)
        XCTAssertEqual(result, .notOperative)
        XCTAssertTrue(fake.claimEmailsAsked.isEmpty, "nothing is read")
        XCTAssertTrue(fake.writes.isEmpty)
    }

    func testASecondLiveAccountOnTheEmailStopsTheStaffFallback() async {
        // The unfolded roster: a second live account on the same email makes the shared-email row ambiguous.
        let visitor = person(storedOrg: "home-org")
        let twin = person("uid-twin")
        let rows = [rowDoc("R-shared", email: "jo@example.test")]
        let alone = FakeFirestore()
        alone.stored["R-shared"] = storedRow(email: "jo@example.test")
        let answer2 = await copy(visitor, roster: [visitor], rows: rows, actor: .staff, fake: alone)
        XCTAssertEqual(answer2, .written("R-shared"))
        let shared = FakeFirestore()
        shared.stored["R-shared"] = storedRow(email: "jo@example.test")
        let answer3 = await copy(visitor, roster: [visitor, twin], rows: rows, actor: .staff, fake: shared)
        XCTAssertEqual(answer3, .noRow)
        XCTAssertTrue(shared.writes.isEmpty)
    }

    /// RULEBOOK 1.179.0 §11: Jo's own company is another one, with £180 a day there. A staff save here copies the phone
    /// number, never that rate, and the status only when this save changed it. For a colleague the copy is as it was.
    func testARateOfAnotherCompanyIsNeverCopiedOntoTheRowHere() async {
        let visitor = person(storedOrg: "home-org")
        let rows = [rowDoc("R-jo", email: "jo@example.test")]
        var rowHere = storedRow()
        rowHere["dayRate"] = nil
        rowHere["payBasis"] = nil

        let phoneOnly = FakeFirestore()
        phoneOnly.stored["R-jo"] = rowHere
        _ = await copy(visitor, rows: rows, actor: .staff, fake: phoneOnly)
        XCTAssertEqual(phoneOnly.writes.first?.1.set.keys.sorted(), ["phone"])
        XCTAssertEqual(phoneOnly.writes.first?.1.remove, [])

        let turnedOff = FakeFirestore()
        turnedOff.stored["R-jo"] = rowHere
        _ = await copy(visitor, rows: rows, actor: .staff, activeHere: false, fake: turnedOff)
        XCTAssertEqual(turnedOff.writes.first?.1.set["isActive"] as? Bool, false)
        XCTAssertNil(turnedOff.writes.first?.1.set["dayRate"])

        let colleague = FakeFirestore()
        colleague.stored["R-jo"] = rowHere
        _ = await copy(person(), rows: rows, actor: .staff, fake: colleague)
        XCTAssertEqual((colleague.writes.first?.1.set["dayRate"] as? NSNumber)?.doubleValue, 180)
    }

    /// RULEBOOK 1.195.0 §11: somebody of another company keeps the phone of their row here when their profile has no number,
    /// but not the number they just took off in My Profile. Nothing else of their account goes onto the row.
    func testANumberTakenOffElsewhereDoesNotStayOnTheRowHere() async throws {
        let visitor = person(mobile: nil, storedOrg: "home-org")
        let rows = [rowDoc("R-jo", email: "jo@example.test")]
        func saved(
            _ who: AppUser, phone: String, previousMobile: String?, actor: RulebookLinkedRosterRowActor = .selfSave,
            home: String? = nil, claims: [String: String]? = nil
        ) async -> [RulebookLinkedRosterRowWrite] {
            let fake = FakeFirestore()
            fake.claims = claims
            var row = storedRow(phone: phone)
            row["firstName"] = "TEST-Name here"
            fake.stored["R-jo"] = row
            _ = await copy(who, rows: rows, actor: actor, previousMobile: previousMobile, homeOrganizationId: home, fake: fake)
            return fake.writes.map { $0.1 }
        }
        let takenOff = await saved(visitor, phone: "07700 900111", previousMobile: "07700 900111")
        XCTAssertEqual(takenOff.map(\.remove), [["phone"]])
        XCTAssertEqual(takenOff.first?.set.count, 0, "no name, trade or pay of the account")

        let companysOwn = await saved(visitor, phone: "07700 900555", previousMobile: "07700 900111")
        XCTAssertTrue(companysOwn.isEmpty, "a number this company gave them stays")
        let noneBefore = await saved(visitor, phone: "07700 900555", previousMobile: nil)
        XCTAssertTrue(noneBefore.isEmpty)
        let changed = await saved(person(storedOrg: "home-org"), phone: "07700 900111", previousMobile: "07700 900111")
        XCTAssertTrue(changed.isEmpty, "a changed number is not put on the row here, as before")
        let somebodyElses = await saved(
            visitor, phone: "07700 900111", previousMobile: "07700 900111", claims: ["jo@example.test": "uid-someone-else"]
        )
        XCTAssertTrue(somebodyElses.isEmpty, "never another account's row")

        // Signed in here, their profile can be this company's membership: it names this company, their account another one.
        let hereTakenOff = await saved(
            person(mobile: nil), phone: "07700 900111", previousMobile: "07700 900111", home: "home-org"
        )
        XCTAssertEqual(hereTakenOff.map(\.remove), [["phone"]])
        let hereCompanysOwn = await saved(
            person(mobile: nil), phone: "07700 900555", previousMobile: "07700 900111", home: "home-org"
        )
        XCTAssertTrue(hereCompanysOwn.isEmpty)
        let hereChanged = await saved(person(), phone: "07700 900111", previousMobile: "07700 900111", home: "home-org")
        XCTAssertEqual(hereChanged.first?.set["phone"] as? String, "07700 900222", "a changed number, as before")

        // In their own company as before: no number, no phone, whoever saves and whatever was there.
        for actor in [RulebookLinkedRosterRowActor.selfSave, .staff] {
            let colleague = await saved(person(mobile: nil), phone: "07700 900555", previousMobile: "07700 900111", actor: actor)
            XCTAssertEqual(colleague.map(\.remove), [["phone"]], actor.rawValue)
        }

        let store = try source("Project Planner/Core/UserStore.swift")
        XCTAssertTrue(store.contains("previousMobile: plan.previous.mobileNumber,"), "My Profile")
        XCTAssertTrue(store.contains("previousMobile: before.mobileNumber,"), "Edit user")
        XCTAssertTrue(store.contains("homeOrganizationId: actor == .selfSave ? firebaseBackend.sharedUserOrganizationId : nil,"))
    }

    /// 1.195.0 §11: a save by staff finds the row of somebody of another company by its link to them, and by an email this
    /// company gave them. For everybody else nothing more is read than before.
    func testStaffFindTheRowThisCompanyGaveSomebodyOfAnotherCompany() async {
        let visitor = person(storedOrg: "home-org")
        let linked = FakeFirestore()
        linked.claims = [:]
        linked.stored["R-linked"] = storedRow(email: "given@example.test")
        let byLink = await copy(visitor, rows: [rowDoc("R-linked", email: "given@example.test", linkedUserId: "uid-jo")], actor: .staff, fake: linked)
        XCTAssertEqual(byLink, .written("R-linked"))
        XCTAssertEqual(linked.claimEmailsAsked, [["jo@example.test", "old@example.test", "given@example.test"]])
        XCTAssertNil(linked.writes.first?.1.set["email"], "the email this company gave them stays")

        let given = FakeFirestore()
        given.givenHere = ["given@example.test"]
        given.claims = ["given@example.test": "uid-jo"]
        given.stored["R-given"] = storedRow(email: "given@example.test")
        let byClaim = await copy(visitor, rows: [rowDoc("R-given", email: "given@example.test")], actor: .staff, fake: given)
        XCTAssertEqual(byClaim, .written("R-given"))

        let somebodyElses = FakeFirestore()
        somebodyElses.claims = ["given@example.test": "uid-someone-else"]
        somebodyElses.stored["R-linked"] = storedRow(email: "given@example.test")
        let refused = await copy(visitor, rows: [rowDoc("R-linked", email: "given@example.test", linkedUserId: "uid-jo")], actor: .staff, fake: somebodyElses)
        XCTAssertEqual(refused, .noRow)

        let colleague = FakeFirestore()
        _ = await copy(person(), rows: [rowDoc("R-jo", email: "jo@example.test", linkedUserId: "uid-jo")], actor: .staff, fake: colleague)
        let own = FakeFirestore()
        _ = await copy(visitor, rows: [rowDoc("R-jo", email: "jo@example.test", linkedUserId: "uid-jo")], actor: .selfSave, fake: own)
        XCTAssertEqual([colleague.askedWhatIsGiven, own.askedWhatIsGiven], [0, 0])
        XCTAssertEqual(colleague.claimEmailsAsked, [["jo@example.test", "old@example.test"]])
    }

    /// A save that changes only the trade of somebody of another company finds their entry as a saved name or mobile does.
    func testATradeAloneFindsTheRowThisCompanyGaveSomebodyOfAnotherCompany() async throws {
        var given = Operative(firstName: "TEST-Jo", lastName: "Nel", email: "given@example.test", startDate: Date(timeIntervalSince1970: 0))
        given.firestoreDocumentId = "TEST-ROW-GIVEN"
        let fake = FakeFirestore()
        fake.givenHere = ["given@example.test"]
        fake.claims = ["given@example.test": "uid-jo"]
        func target(_ user: AppUser) async -> String? {
            await UserStore.tradeTargetOperativeRow(for: user, organizationId: org, roster: [user], in: [given], io: fake.io)?.documentId
        }
        let visitor = person(mobile: "07700 900111", storedOrg: "home-org")
        XCTAssertNil(UserStore.syncTargetOperativeRow(for: visitor, in: [given]), "not on their account's email")
        let found = await target(visitor)
        XCTAssertEqual(found, "TEST-ROW-GIVEN")
        XCTAssertEqual(fake.claimEmailsAsked, [["jo@example.test", "given@example.test"]])

        fake.claims = ["given@example.test": "uid-other"]
        let anothers = await target(visitor)
        XCTAssertNil(anothers, "a row this company gave somebody else is left alone")
        let member = await target(person(mobile: "07700 900111"))
        XCTAssertNil(member, "everybody of this company as before")
        XCTAssertEqual(fake.askedWhatIsGiven, 2, "and nothing more is read for them")

        let store = try source("Project Planner/Core/UserStore.swift")
        let copy = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "private func syncStaffTradeFromUserToRoster(", in: store))
        XCTAssertTrue(copy.contains("await tradeRow(of: user, operativeStore: operativeStore)"))
        XCTAssertFalse(copy.contains("syncTargetOperativeRow("))
    }

    func testAGoneRowIsNeverCreatedAndAFailedWriteIsShown() async {
        let gone = FakeFirestore()
        let result = await copy(person(), rows: [rowDoc("R-jo", email: "jo@example.test")], actor: .selfSave, fake: gone)
        XCTAssertEqual(result, .rowGone("R-jo"))
        XCTAssertTrue(gone.writes.isEmpty)
        XCTAssertNil(result.errorMessage)

        let refused = FakeFirestore()
        refused.stored["R-jo"] = storedRow()
        refused.writeError = NSError(domain: "test", code: 7, userInfo: [NSLocalizedDescriptionKey: "Missing or insufficient permissions."])
        let failed = await copy(person(), rows: [rowDoc("R-jo", email: "jo@example.test")], actor: .selfSave, fake: refused)
        XCTAssertEqual(failed, .failed("Missing or insufficient permissions."))
        XCTAssertEqual(failed.errorMessage, "Saved. Updating your Operatives record failed: Missing or insufficient permissions.")
    }

    /// RULEBOOK 1.159.0 §11 `profileSaveStepFailedText`: Edit User names the person whose Operatives row was not updated.
    func testAStaffSaveSaysWhoseOperativesRowWasNotUpdated() {
        let failed = LinkedRowCopyResult.failed("Missing or insufficient permissions.")
        XCTAssertEqual(
            failed.message(actor: .staff, name: "TEST-Ann Lee"),
            "TEST-Ann Lee's profile was saved, but updating their Operatives record failed: Missing or insufficient permissions. Open their profile and check it."
        )
        XCTAssertNil(LinkedRowCopyResult.written("r").message(actor: .staff, name: "TEST-Ann Lee"))
    }

    /// Edit User stays open with that message, and closes when there is none (checked in the source).
    func testEditUserStaysOpenWhenTheOperativesRowWasNotUpdated() throws {
        let screen = try source("Project Planner/Views/ManageUsersView.swift")
        let shown = try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: "if let rowCopyFailure {", in: screen))
        XCTAssertTrue(shown.contains("saveErrorMessage = rowCopyFailure"))
        XCTAssertFalse(shown.contains("dismiss()"))
        XCTAssertTrue(screen.contains("if tradeSuccess { rowCopyFailure = userStore.lastLinkedRowCopyError }"))
        XCTAssertTrue(screen.contains("if identitySuccess, let failure = userStore.lastLinkedRowCopyError { rowCopyFailure = failure }"))
    }

    func testAnUnansweredRulebookIsShownNotSaved() {
        let message = LinkedRowCopyResult.rulebookUnavailable.errorMessage
        XCTAssertNotNil(message)
        XCTAssertTrue(message?.hasPrefix("Saved. Updating your Operatives record failed") == true)
        for quiet in [LinkedRowCopyResult.notOperative, .noRow, .rowGone("r"), .nothingToWrite("r"), .written("r")] {
            XCTAssertNil(quiet.errorMessage)
        }
    }

    func testMyProfilePatchesOnlyTheSignedInPersonsOwnDocument() {
        // An admin whose roster row (found by an email fallback) is another same-email document.
        let me = person("uid-me")
        let otherSameEmailDoc = person("uid-old-invite")
        let plan = UserStore.ownMobilePatch(me: me, exactRosterRow: otherSameEmailDoc, mobileNumber: " 07700 900333 ")
        XCTAssertEqual(plan.userId, "uid-me")
        XCTAssertEqual(plan.saved.id, "uid-me")
        XCTAssertEqual(plan.previous.id, "uid-me")
        XCTAssertEqual(plan.mobileNumber, "07700 900333")
        XCTAssertNil(UserStore.ownMobilePatch(me: me, exactRosterRow: nil, mobileNumber: "  ").mobileNumber, "empty clears")

        // The level comes only from the roster row with exactly that id.
        var row = person("UID-ME")
        row.permissions.operativeMode = false
        XCTAssertFalse(UserStore.ownMobilePatch(me: me, exactRosterRow: row, mobileNumber: "1").saved.permissions.operativeMode)
        XCTAssertTrue(UserStore.ownMobilePatch(me: me, exactRosterRow: otherSameEmailDoc.withOperativeMode(false), mobileNumber: "1")
            .saved.permissions.operativeMode, "another document's level is never taken")
    }

    func testMyProfilePatchUsesTheAccountsOwnNamesAndEmailNotThisCompanysName() {
        var me = person("uid-me", email: "me@example.test")
        // This company's name for them laid over the account name.
        me.firstName = "TEST-Jonny"
        me.surname = "Company"
        me.orgNameOverlay = OrgNameOverlay(firstName: "TEST-Jonny", surname: "Company", accountFirstName: "TEST-Jo", accountSurname: "Nel")
        let plan = UserStore.ownMobilePatch(me: me, exactRosterRow: nil, mobileNumber: "07700 900333")
        XCTAssertEqual(plan.firstName, "TEST-Jo")
        XCTAssertEqual(plan.surname, "Nel")
        XCTAssertEqual(plan.email, "me@example.test")
        XCTAssertEqual(plan.previous.firstName, "TEST-Jo", "the diff base is the account name, so no name field is written")
        XCTAssertEqual(plan.previous.surname, "Nel")
        XCTAssertNil(plan.previous.orgNameOverlay)
        // The users document diff the rulebook makes from these inputs holds the phone only.
        let changes = FirebaseBackend.userIdentityChanges(
            firstName: plan.firstName,
            surname: plan.surname,
            email: plan.email,
            mobileNumber: plan.mobileNumber,
            previous: plan.previous
        )
        XCTAssertEqual(changes.map { Set($0.keys) }, Set(["mobileNumber"]))
    }

    func testARefusedProfileWriteNeverCopiesTheRow() async {
        var copied = false
        let refused = await UserStore.saveOwnProfileThenCopy(
            patchProfile: { throw NSError(domain: "test", code: 7, userInfo: [NSLocalizedDescriptionKey: "refused"]) },
            copyRow: { copied = true }
        )
        XCTAssertEqual(refused, "refused")
        XCTAssertFalse(copied)

        let saved = await UserStore.saveOwnProfileThenCopy(patchProfile: {}, copyRow: { copied = true })
        XCTAssertNil(saved)
        XCTAssertTrue(copied)
    }

    func testTheIdentitySaveCopiesThroughTheRulebookNotTheEmailMatch() throws {
        let store = try source("Project Planner/Core/UserStore.swift")
        XCTAssertTrue(store.contains("await copyProfileToLinkedOperativeRow("))
        XCTAssertTrue(store.contains("CanonicalBusinessEngine.linkedRosterRowFor("))
        XCTAssertTrue(store.contains("CanonicalBusinessEngine.linkedRosterRowProfileFields("))
        XCTAssertEqual(
            store.components(separatedBy: "canChangePay(of: user) && !ownCompanyIsAnother(user)").count - 1, 2,
            "the copy at app start and a new entry never take the rate of another company"
        )
        // The 1.108 email-matched copy is gone (it could take another account's row).
        XCTAssertFalse(store.contains("opStore.operatives.firstIndex(where: {\n                    $0.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == oldEmailNorm"))
    }
}

private extension AppUser {
    func withOperativeMode(_ on: Bool) -> AppUser {
        var copy = self
        copy.permissions.operativeMode = on
        return copy
    }
}
