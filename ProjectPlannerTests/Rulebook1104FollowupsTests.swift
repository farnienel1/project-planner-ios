//
//  Rulebook1104FollowupsTests.swift
//  Follow-ups after iOS 1.103.0 (owner: "fix the issues"):
//  1. A person / list-row delete keeps the RULEBOOK 1.59.0 §11 former-person record (`formerPersonRecordNeeded`,
//     `formerPersonRecordFields`, `userDeleteWrites` `formerPerson` / `formerRows`), as web `userStore.deleteUser`.
//  2. "Create revision" matches the writer under every id (web `userIdsSharingEmail`) and reads the sheet filed under
//     the person's older id.
//  4. A Book labour row's account is also found through `formerUserIds` (web `bookLabourUserForRowAsStored`).
//  5. A pending person's booking in an edited group is shown and kept as it is (RULEBOOK 1.102.0 §11).
//  (3, the report argument, is in `Rulebook1103Tests`.) Every rule answer comes from the packed script.
//

import XCTest
@testable import Project_Planner

@MainActor
final class Rulebook1104FollowupsTests: XCTestCase {
    private let org = "org-1104"

    private func account(_ id: String, email: String, passwordSet: Bool = true) -> AppUser {
        AppUser(
            id: id,
            email: email,
            organizationId: org,
            role: .operative,
            firstName: "TEST-\(id)",
            surname: "Person",
            isActive: true,
            passwordSet: passwordSet,
            permissions: UserPermissions(operativeMode: true)
        )
    }

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: 1. Former people

    func testRecordNeededReadsUnknownCountsAsMaybe() {
        XCTAssertTrue(CanonicalBusinessEngine.formerPersonRecordNeeded(counts: ["bookings": 0, "leaveRecords": nil]))
        XCTAssertTrue(CanonicalBusinessEngine.formerPersonRecordNeeded(counts: ["bookings": 2]))
        XCTAssertFalse(CanonicalBusinessEngine.formerPersonRecordNeeded(counts: ["bookings": 0, "leaveRecords": 0, "timesheets": 0]))
    }

    func testUserRecordHoldsOnlyWhatTheDocumentCarries() throws {
        let stored: [String: Any] = [
            "firstName": "Jane", "surname": "Smith", "email": "Jane@X.test",
            "formerUserIds": ["old-1"], "sameEmailUserIds": [], "displayName": NSNull(), "passwordSet": true,
        ]
        let record = try XCTUnwrap(CanonicalBusinessEngine.formerPersonRecordFields(
            person: CanonicalBusinessEngine.formerPersonUserSource(id: "u-1", data: stored),
            deletedBy: "admin-1"
        ))
        let fields = try XCTUnwrap(record["fields"] as? [String: Any])
        XCTAssertEqual(fields["displayName"] as? String, "Jane Smith")
        XCTAssertEqual(fields["email"] as? String, "jane@x.test")
        XCTAssertEqual(fields["personIds"] as? [String], ["u-1", "old-1"])
        XCTAssertEqual(fields["deletedBy"] as? String, "admin-1")
        XCTAssertEqual(record["serverTimestampFields"] as? [String], ["deletedAt"])
    }

    func testRowRecordUsesTheRowsAccountLinks() throws {
        let row: [String: Any] = ["firstName": "Jo", "lastName": "Nel", "email": "jo@x.test", "linkedUserId": "uid-jo"]
        let record = try XCTUnwrap(CanonicalBusinessEngine.formerPersonRecordFields(
            person: CanonicalBusinessEngine.formerPersonRowSource(id: "op-9", data: row),
            deletedBy: "admin-1"
        ))
        let fields = try XCTUnwrap(record["fields"] as? [String: Any])
        XCTAssertEqual(fields["displayName"] as? String, "Jo Nel")
        XCTAssertEqual(fields["personIds"] as? [String], ["op-9", "uid-jo"])
    }

    /// The step that deletes the person's own account document. Since RULEBOOK 1.195.0 §11 an admin's plan starts with a step
    /// of its own before it: one optional delete of the company's details of them (`memberDetails`).
    private func accountStep(of userId: String, in steps: [[String: Any]]) throws -> [String: Any] {
        let details = steps.first?["writes"] as? [[String: Any]] ?? []
        XCTAssertEqual(details.map { $0["path"] as? String }, ["organizations/\(org)/memberDetails/\(userId)"])
        XCTAssertEqual(details.map { $0["optional"] as? Bool }, [true])
        let step = try XCTUnwrap(steps.dropFirst().first)
        XCTAssertEqual((step["writes"] as? [[String: Any]])?.first?["path"] as? String, "users/\(userId)")
        return step
    }

    func testDeletePlanWritesEachRecordWithItsDocumentsDelete() throws {
        let user = account("u-1", email: "jane@x.test")
        let person = try XCTUnwrap(CanonicalBusinessEngine.formerPersonRecordFields(
            person: CanonicalBusinessEngine.formerPersonUserSource(id: "u-1", data: ["firstName": "Jane", "surname": "Smith", "email": "jane@x.test"]),
            deletedBy: "admin-1"
        ))
        let row = try XCTUnwrap(CanonicalBusinessEngine.formerPersonRecordFields(
            person: CanonicalBusinessEngine.formerPersonRowSource(id: "op-1", data: ["firstName": "Jane", "lastName": "Smith", "email": "jane@x.test"]),
            deletedBy: "admin-1"
        ))
        let input = UserStore.userDeleteInput(
            organizationId: org, user: user, actorUserId: "admin-1", roster: [],
            bookings: [], managerSiteBookings: [],
            operativeRows: [["id": "op-1", "email": "jane@x.test", "userId": ""]],
            managerRows: [], invitations: [], actorManagesOperatives: false, members: nil,
            formerPerson: person, formerRows: ["operatives/op-1": row]
        )
        let steps = try XCTUnwrap(CanonicalBusinessEngine.callJSON("userDeleteWrites", arguments: [input]) as? [[String: Any]])
        func writes(_ step: [String: Any]) -> [[String: Any]] { step["writes"] as? [[String: Any]] ?? [] }
        let account = try accountStep(of: "u-1", in: steps)
        let accountRecord = writes(account).first { ($0["path"] as? String) == "organizations/\(org)/deletedPeople/u-1" }
        XCTAssertEqual(accountRecord?["op"] as? String, "set")
        XCTAssertEqual(accountRecord?["optional"] as? Bool, true, "optional: refused by older rules, the delete still goes ahead")
        XCTAssertTrue(writes(account).contains { ($0["path"] as? String) == "users/u-1" }, "in the batch that deletes users/{id}")
        let rowStep = try XCTUnwrap(steps.first { writes($0).contains { ($0["path"] as? String) == "organizations/\(org)/deletedPeople/op-1" } })
        XCTAssertTrue(writes(rowStep).contains { ($0["path"] as? String) == "organizations/\(org)/operatives/op-1" && ($0["op"] as? String) == "delete" })
    }

    func testNoRecordInputGivesTheOldPlan() throws {
        let input = UserStore.userDeleteInput(
            organizationId: org, user: account("u-2", email: "b@x.test"), actorUserId: "admin-1", roster: [],
            bookings: [], managerSiteBookings: [], operativeRows: [], managerRows: [], invitations: [],
            actorManagesOperatives: false, members: nil
        )
        XCTAssertTrue(input["formerPerson"] is NSNull)
        let steps = try XCTUnwrap(CanonicalBusinessEngine.callJSON("userDeleteWrites", arguments: [input]) as? [[String: Any]])
        let paths = steps.flatMap { ($0["writes"] as? [[String: Any]] ?? []).compactMap { $0["path"] as? String } }
        XCTAssertFalse(paths.contains { $0.contains("/deletedPeople/") })
    }

    func testRosterRowsBelongByEmailIdOrLinkNeverSomeoneElsesEmail() {
        func belongs(_ id: String, _ data: [String: Any]) -> Bool? {
            CanonicalBusinessEngine.personRosterRowBelongs(
                id: id, data: data, personIds: ["u-1", "OLD-1"], email: "jane@x.test", accounts: nil, emailClaimUserId: nil
            )
        }
        XCTAssertEqual(belongs("x", ["email": "JANE@x.test"]), true)
        XCTAssertEqual(belongs("old-1", ["email": ""]), true)
        XCTAssertEqual(belongs("row", ["linkedUserId": "U-1"]), true)
        XCTAssertEqual(belongs("row", ["linkedUserId": "u-1", "email": "other@x.test"]), false)
        XCTAssertEqual(PersonRosterRows.emailQueryValues(["Jane@X.test", "jane@x.test"]), ["Jane@X.test", "jane@x.test"])
        XCTAssertEqual(PersonRosterRows.link(["userId": " uid-1 "]), "uid-1")
    }

    func testDeletePathsCallTheRulebook() throws {
        let store = try source("Project Planner/Core/UserStore.swift")
        XCTAssertTrue(store.contains("formerPersonNeeded("))
        XCTAssertTrue(store.contains("formerPerson: formerPerson"))
        XCTAssertTrue(store.contains("managerRows: actorManagesOperatives ? [] :"), "an Operatives manager's plan leaves managers rows out")
        XCTAssertTrue(store.contains("managerRowsFound.map(\\.id)"), "bookings are looked up under managers row ids too")
        let backend = try source("Project Planner/FirebaseBackend.swift")
        XCTAssertTrue(backend.contains("deleteRosterRowKeepingFormerPerson(collection: \"operatives\""))
        XCTAssertTrue(backend.contains("deleteRosterRowKeepingFormerPerson(collection: \"managers\""))
        XCTAssertFalse(CanonicalBusinessEngine.formerPersonRecordSkippedMessage.isEmpty)
    }

    func testDeleteReadsUnderOwnIdAndFormerIdsOnly() {
        let stored: [String: Any] = ["formerUserIds": ["invite-old", "", "invite-old"], "sameEmailUserIds": ["sibling-doc"]]
        XCTAssertEqual(UserStore.deleteReadPersonIds(userId: "u-1", stored: stored), ["u-1", "invite-old"],
                       "same-email sibling documents are other documents, never read as this person's")
        XCTAssertEqual(UserStore.deleteReadPersonIds(userId: "u-1", stored: [:]), ["u-1"])
    }

    func testRefusedRecordIsDroppedAndTheDeleteStillGoesAhead() throws {
        let person = try XCTUnwrap(CanonicalBusinessEngine.formerPersonRecordFields(
            person: CanonicalBusinessEngine.formerPersonUserSource(id: "u-1", data: ["firstName": "Jane", "email": "jane@x.test"]),
            deletedBy: "admin-1"
        ))
        let input = UserStore.userDeleteInput(
            organizationId: org, user: account("u-1", email: "jane@x.test"), actorUserId: "admin-1", roster: [],
            bookings: [], managerSiteBookings: [], operativeRows: [], managerRows: [], invitations: [],
            actorManagesOperatives: false, members: nil, formerPerson: person
        )
        let steps = try XCTUnwrap(CanonicalBusinessEngine.callJSON("userDeleteWrites", arguments: [input]) as? [[String: Any]])
        let accountWrites = try XCTUnwrap(accountStep(of: "u-1", in: steps)["writes"] as? [[String: Any]])
        let retry = try XCTUnwrap(UserStore.userDeleteRetryWithoutOptional(accountWrites))
        XCTAssertTrue(retry.formerRecordDropped, "the deleter is told")
        let paths = retry.rest.compactMap { $0["path"] as? String }
        XCTAssertTrue(paths.contains("users/u-1"), "the person is still deleted")
        XCTAssertFalse(paths.contains { $0.contains("/deletedPeople/") })
        XCTAssertFalse(retry.rest.contains { ($0["optional"] as? Bool) == true })
        // An optional delete only (the name entry): retried, but no record was dropped.
        let deletesOnly = accountWrites.filter { ($0["op"] as? String) != "set" }
        XCTAssertEqual(UserStore.userDeleteRetryWithoutOptional(deletesOnly)?.formerRecordDropped, false)
        // Nothing optional: the refusal stands.
        XCTAssertNil(UserStore.userDeleteRetryWithoutOptional([["op": "delete", "path": "users/u-1"]]))
    }

    /// Fault 77 (owner 24 Dec): the account was gone and a later step was refused; the app said "deleted" and the person's
    /// future bookings stayed on the schedule. It says what was not removed, in the website's sentence.
    func testADeleteThatStoppedPartWaySaysWhatIsLeft() throws {
        let error = NSError(domain: "FIRFirestoreErrorDomain", code: 7, userInfo: [NSLocalizedDescriptionKey: "Missing or insufficient permissions."])
        let input = UserStore.userDeleteInput(
            organizationId: org, user: account("u-1", email: "jane@x.test"), actorUserId: "admin-1", roster: [],
            bookings: [["id": "b-1", "operativeId": "u-1", "dateMs": Date().addingTimeInterval(864_000).timeIntervalSince1970 * 1000]],
            managerSiteBookings: [],
            operativeRows: [["id": "op-1", "email": "jane@x.test", "userId": ""]],
            managerRows: [], invitations: [["id": "i-1", "email": "jane@x.test"]],
            actorManagesOperatives: false, members: nil
        )
        let steps = try XCTUnwrap(CanonicalBusinessEngine.callJSON("userDeleteWrites", arguments: [input]) as? [[String: Any]])
        // The first step is the company's own details of them, before the account's (RULEBOOK 1.195.0 §11).
        XCTAssertEqual(steps.map { $0["step"] as? String }, ["account", "account", "bookings", "rosterRows", "invitations"])
        func said(_ index: Int) -> String? {
            PersonDeleteStopped.after(name: "TEST-Jane Smith", steps: steps, refusedAt: index, error: error)?.message
        }
        XCTAssertEqual(said(2), "TEST-Jane Smith was deleted, but removing their future bookings, their row in the Operatives and Managers "
            + "lists and their invitation failed: Missing or insufficient permissions. Check the schedule.")
        XCTAssertEqual(said(3), "TEST-Jane Smith was deleted, but removing their row in the Operatives and Managers lists and their "
            + "invitation failed: Missing or insufficient permissions.")
        XCTAssertEqual(said(4), "TEST-Jane Smith was deleted, but removing their invitation failed: Missing or insufficient permissions.")
        XCTAssertNil(said(5), "every step ran")
        XCTAssertEqual(
            PersonDeleteStopped.jobsLeft(name: "TEST-Jane Smith", error: error).message,
            "TEST-Jane Smith was deleted, but removing them from their jobs failed: Missing or insufficient permissions. Check their jobs' managers.",
            "the website's words"
        )
        XCTAssertEqual(
            PersonDeleteStopped.notDeleted(name: "TEST-Jane Smith", error: error),
            PersonDeleteStopped(title: "Could not delete", message: "TEST-Jane Smith was not deleted: Missing or insufficient permissions.")
        )

        let store = try source("Project Planner/Core/UserStore.swift")
        XCTAssertTrue(store.contains("outcome = try await UserDeleteRun.start("))
        XCTAssertTrue(try source("Project Planner/Core/UserStore+PeopleAccess.swift").contains("PersonDeleteStopped.left(name: shownName, gone: outcome.gone"))
        let screens = try source("Project Planner/Views/ManageUsersView.swift")
        XCTAssertEqual(screens.components(separatedBy: "let stopped = await userStore.deleteUser(").count - 1, 2, "the list and Edit user")
        XCTAssertEqual(screens.components(separatedBy: "PersonDeleteStoppedAlert(stopped: $deleteStopped").count - 1, 2)
        let operatives = try source("Project Planner/Views/OperativesView.swift")
        XCTAssertEqual(operatives.components(separatedBy: "PersonDeleteStoppedAlert(stopped: $deleteStopped").count - 1, 2)
    }

    /// RULEBOOK 1.195.0 §11: the first step (the company's own details of them) refused by the security rules stops nothing,
    /// and nobody is told of it.
    func testARefusedFirstStepStopsNothing() async throws {
        let input = UserStore.userDeleteInput(
            organizationId: org, user: account("u-1", email: "jane@x.test"), actorUserId: "admin-1", roster: [],
            bookings: [], managerSiteBookings: [], operativeRows: [], managerRows: [], invitations: [],
            actorManagesOperatives: false, members: nil
        )
        let steps = try XCTUnwrap(CanonicalBusinessEngine.callJSON("userDeleteWrites", arguments: [input]) as? [[String: Any]])
        _ = try accountStep(of: "u-1", in: steps)
        var saved: [String] = []
        let io = UserDeleteIO(
            commit: { writes in
                let paths = writes.compactMap { $0["path"] as? String }
                if paths.contains(where: { $0.contains("/memberDetails/") }) {
                    throw NSError(domain: "FIRFirestoreErrorDomain", code: 7)
                }
                saved += paths
            },
            look: { _ in ServerCopy(state: .refused) },
            lookAtAccount: { ServerCopy(state: .found) }
        )
        let outcome = try await UserDeleteRun.start(
            UserDeleteRun(userId: "u-1", steps: steps, formerRecordSkipped: false, onEmail: nil, io: io), key: UUID().uuidString
        )
        XCTAssertTrue(outcome.gone)
        XCTAssertFalse(outcome.formerRecordSkipped)
        XCTAssertNil(outcome.left)
        XCTAssertEqual(saved.first, "users/u-1")
        XCTAssertFalse(saved.contains { $0.contains("/memberDetails/") })
    }

    func testRecordDueButNotBuiltIsReported() throws {
        let store = try source("Project Planner/Core/UserStore.swift")
        XCTAssertTrue(store.contains("if personRecordDue && formerPerson == nil { formerRecordSkipped = true }"))
        XCTAssertTrue(store.contains("let storedUser = try await db.collection(\"users\")"), "a failed users read stops the delete")
        XCTAssertFalse(store.contains("rowsFor(\"operatives\", memory:"), "server rows only, no in-memory fill-in")
        let backend = try source("Project Planner/Core/FirebaseBackend+FormerPeople.swift")
        XCTAssertTrue(backend.contains("return keep"), "a due record that could not be built is reported")
        // No deleter: the rulebook builds no record, so the path above is the one taken.
        XCTAssertNil(CanonicalBusinessEngine.formerPersonRecordFields(
            person: CanonicalBusinessEngine.formerPersonRowSource(id: "op-1", data: [:]), deletedBy: ""
        ))
    }

    // MARK: 2. Create revision

    func testRevisionWriterAliasIdsIncludeEveryAccountOnTheEmail() {
        var writer = account("w-1", email: "Lm@x.test")
        writer.sameEmailUserIds = ["w-old"]
        let second = account("w-2", email: "lm@x.test")
        let other = account("o-1", email: "other@x.test")
        XCTAssertEqual(
            Set(TimesheetDraftStore.revisionWriterAliasIds(writer, users: [writer, second, other])),
            ["w-old", "w-1", "w-2"]
        )
    }

    /// The writer's alias ids are the shared same-person rule (`personIdSet` via `RulebookPeople.ownerIds`), never the
    /// screen's own email lookup.
    func testRevisionWriterAliasIdsUseThePersonIdSetRule() throws {
        var writer = account("w-1", email: "lm@x.test")
        writer.formerUserIds = ["w-invite"]
        let second = account("w-2", email: "LM@x.test")
        let users = [writer, second]
        XCTAssertEqual(
            Set(TimesheetDraftStore.revisionWriterAliasIds(writer, users: users)),
            Set(RulebookPeople.ownerIds(for: writer, users: users))
        )
        XCTAssertTrue(TimesheetDraftStore.revisionWriterAliasIds(writer, users: users).contains("w-invite"))
        let view = try source("Project Planner/Views/InvoicingView.swift")
        let start = try XCTUnwrap(view.range(of: "static func revisionWriterAliasIds("))
        let body = String(view[start.lowerBound...].prefix(600))
        XCTAssertTrue(body.contains("RulebookPeople.ownerIds(for: writer, roster: roster)"))
        XCTAssertFalse(body.contains("users.filter"), "no own same-email lookup")
    }

    func testReviewerCreateRevisionReadsTheSheetFiledUnderTheOlderId() throws {
        let view = try source("Project Planner/Views/InvoicingView.swift")
        let start = try XCTUnwrap(view.range(of: "private func createRevisionForPerson()"))
        let body = String(view[start.lowerBound...].prefix(2000))
        XCTAssertTrue(body.contains("sheetUserId: sheetUserId"))
    }

    // MARK: 4. Book labour row account

    func testRowAccountIsFoundThroughFormerIds() {
        var live = account("live", email: "jo@x.test")
        live.formerUserIds = ["INVITE-OLD"]
        var other = account("other", email: "b@x.test")
        other.sameEmailUserIds = ["alias-1"]
        XCTAssertEqual(BookablePeople.accountForRow([live, other], ids: ["invite-old"])?.id, "live")
        XCTAssertEqual(BookablePeople.accountForRow([live, other], ids: ["ALIAS-1"])?.id, "other")
        XCTAssertEqual(BookablePeople.accountForRow([live, other], ids: ["Live"])?.id, "live")
        XCTAssertNil(BookablePeople.accountForRow([live, other], ids: ["nobody"]))
    }

    // MARK: 5. A pending person in a group edit

    func testPendingPersonsGroupBookingIsKeptAsIs() {
        let bookableId = UUID()
        let pendingId = UUID()
        let person = ScheduleBookablePerson(
            operativeId: bookableId, userId: "live", name: "TEST-Live", email: "live@x.test",
            roleLabel: "Operative", tradeLabel: "", hasPastBookingOnProject: true
        )
        let project = UUID()
        let mine = Booking(operativeId: bookableId, projectId: project, date: Date(), timeSlot: .fullDay, bookedBy: "lm")
        let pending = Booking(operativeId: pendingId, projectId: project, date: Date(), timeSlot: .fullDay, bookedBy: "lm")
        let split = ScheduleEditPrefill.splitGroup([mine, pending], people: [person])
        XCTAssertEqual(split.editable.map(\.id), [mine.id])
        XCTAssertEqual(split.kept.map(\.id), [pending.id], "shown and kept, never dropped or re-booked")
        // Kept bookings keep the group together; otherwise as before.
        XCTAssertEqual(ScheduleEditPrefill.savedGroupId(editingGroupId: "g-1", keptCount: 1, bookedPeopleCount: 1), "g-1")
        XCTAssertNil(ScheduleEditPrefill.savedGroupId(editingGroupId: "g-1", keptCount: 0, bookedPeopleCount: 1))
        XCTAssertEqual(ScheduleEditPrefill.savedGroupId(editingGroupId: nil, keptCount: 0, bookedPeopleCount: 2) { "new" }, "new")
    }

    func testKeptBookingLabelSaysPendingOnlyForPendingPeople() {
        let pending = account("kept-pending", email: "p@x.test", passwordSet: false)
        var inactive = account("kept-inactive", email: "i@x.test")
        inactive.isActive = false
        let project = UUID()
        func booking(_ raw: String) -> Booking {
            Booking(operativeId: Booking.internalOperativeId(for: raw), projectId: project, date: Date(), timeSlot: .fullDay, bookedBy: "lm")
        }
        let users = [pending, inactive]
        XCTAssertEqual(ScheduleEditPrefill.keptBookingNote(booking("kept-pending"), users: users, operatives: []), ScheduleEditPrefill.keptPendingNote)
        XCTAssertEqual(ScheduleEditPrefill.keptBookingNote(booking("kept-inactive"), users: users, operatives: []), ScheduleEditPrefill.keptNotBookableNote)
        XCTAssertEqual(ScheduleEditPrefill.keptBookingNote(booking("nobody-known"), users: users, operatives: []), ScheduleEditPrefill.keptNotBookableNote)
        // An Operatives row on a pending invite's email reads pending too.
        let row = Operative(firstName: "TEST-Row", lastName: "P", email: "P@x.test", startDate: Date(timeIntervalSince1970: 0))
        let rowBooking = Booking(operativeId: row.id, projectId: project, date: Date(), timeSlot: .fullDay, bookedBy: "lm")
        XCTAssertEqual(ScheduleEditPrefill.keptBookingNote(rowBooking, users: users, operatives: [row]), ScheduleEditPrefill.keptPendingNote)
    }

    func testGroupPrefillWaitsForThePeopleToLoad() throws {
        XCTAssertFalse(ScheduleEditPrefill.groupPrefillReady(usersLoading: true, operativesLoaded: true, rosterCount: 3))
        XCTAssertFalse(ScheduleEditPrefill.groupPrefillReady(usersLoading: false, operativesLoaded: false, rosterCount: 3))
        XCTAssertFalse(ScheduleEditPrefill.groupPrefillReady(usersLoading: false, operativesLoaded: true, rosterCount: 0),
                       "an empty roster would put every booking among the kept ones")
        XCTAssertTrue(ScheduleEditPrefill.groupPrefillReady(usersLoading: false, operativesLoaded: true, rosterCount: 3))
        // With nobody on the bookable list yet, everyone would be "kept" — which is why the view waits.
        let project = UUID()
        let b = Booking(operativeId: UUID(), projectId: project, date: Date(), timeSlot: .fullDay, bookedBy: "lm")
        XCTAssertEqual(ScheduleEditPrefill.splitGroup([b], people: []).kept.count, 1)
        let view = try source("Project Planner/Views/ScheduleOperativeView.swift")
        XCTAssertTrue(view.contains("ScheduleEditPrefill.groupPrefillReady("))
        XCTAssertTrue(view.contains("operativesLoaded: operativeStore.operativesLoadedForOpenOrganization"))
        // Readiness never uses "not loading": that is also true before the Operatives list has started loading.
        // (The waiting note may read `operativeStore.isLoading` to show its spinner; readiness may not.)
        let readyCall = try XCTUnwrap(view.range(of: "ScheduleEditPrefill.groupPrefillReady("))
        let readyArgs = view[readyCall.upperBound...].prefix { $0 != ")" }
        XCTAssertFalse(readyArgs.contains("operativeStore.isLoading"),
                       "not loading is also true before the Operatives list has started loading")
        XCTAssertTrue(view.contains("if applyPrefillFromEditingGroup(gid) { didApplyEditingGroupPrefill = true }"))
        // While it waits, the screen says so (never a silent empty form).
        XCTAssertTrue(view.contains("if editingGroupId != nil && !didApplyEditingGroupPrefill {"))
        XCTAssertTrue(view.contains("ScheduleEditPrefill.groupPrefillWaitState("))
        XCTAssertTrue(view.contains("isOnline: smartCache.isOnline"), "the observed online state, not a static flag")
        XCTAssertTrue(view.contains(".accessibilityIdentifier(\"scheduleOperative.groupPrefillWaiting\")"))
        XCTAssertEqual(ScheduleEditPrefill.waitingForPeopleNote, "Loading people…")
    }

    /// A one-off load that returned a list (the server's, or the non-empty cache fallback of
    /// `getDocumentsPreferringServer`, so an offline group edit works) marks the Operatives list loaded; a load that failed
    /// with an error never does, so the group edit never prefills from an empty list.
    func testOnlyAReturnedOperativesListCountsAsLoaded() throws {
        let store = OperativeStore()
        store.markOperativesLoaded(organizationId: "TEST-ORG")
        XCTAssertEqual(store.operativesLoadedOrganizationId, "TEST-ORG")
        store.discardInMemoryForOrganizationSwitch()
        XCTAssertNil(store.operativesLoadedOrganizationId)

        let text = try source("Project Planner/Core/OperativeStore.swift")
        XCTAssertEqual(text.components(separatedBy: "operativesLoadedOrganizationId = ").count - 1, 2,
                       "set only in markOperativesLoaded and cleared on a company switch")
        // In loadData the mark sits right after the returned list is stored (anchored on that line, not on the first
        // `markOperativesLoaded` call, which is in `markOperativesServerSnapshot`).
        let loaded = try XCTUnwrap(text.range(of: "from Firebase (filtered from \\(firebaseOperatives.count) docs)\")\n                        isOffline = false\n"))
        let after = String(text[loaded.upperBound...].prefix(500))
        XCTAssertTrue(after.contains("markOperativesLoaded(organizationId: organizationId)"))
        // The catch (a failed load) and the defer (which also runs on failure) never mark it loaded.
        let catchStart = try XCTUnwrap(text.range(of: "self.errorMessage = error.localizedDescription\n                self.isLoading = false\n                print(\"🔥🔥🔥 DEBUG: Error loading operatives"))
        XCTAssertFalse(String(text[catchStart.upperBound...].prefix(1500)).contains("markOperativesLoaded"))
        let deferStart = try XCTUnwrap(text.range(of: "finishedLoadOrganizationId = loadingOrganizationId"))
        XCTAssertFalse(String(text[deferStart.upperBound...].prefix(200)).contains("operativesLoaded"))
    }

    func testGroupPrefillWaitStateSaysWhy() {
        typealias P = ScheduleEditPrefill
        func state(usersLoading: Bool = false, usersFailed: Bool = false, operativesLoading: Bool = false,
                   operativesFailed: Bool = false, operativesLoaded: Bool = true, rosterCount: Int = 3,
                   bookingsLoading: Bool = false, isOnline: Bool = true) -> P.GroupPrefillWaitState {
            P.groupPrefillWaitState(usersLoading: usersLoading, usersFailed: usersFailed, operativesLoading: operativesLoading,
                                    operativesFailed: operativesFailed, operativesLoaded: operativesLoaded,
                                    rosterCount: rosterCount, bookingsLoading: bookingsLoading, isOnline: isOnline)
        }
        // People ready but no prefill: the group is not on the schedule (no spinner)...
        XCTAssertEqual(state(), .groupMissing)
        XCTAssertEqual(P.groupPrefillWaitNote(.groupMissing), "This booking is no longer on the schedule.")
        // ...unless the schedule itself is still loading.
        XCTAssertEqual(state(bookingsLoading: true), .loading)
        // Loading people: the spinner, even with a stale error from an earlier load.
        XCTAssertEqual(state(operativesLoading: true, operativesFailed: true, operativesLoaded: false), .loading)
        XCTAssertEqual(state(usersLoading: true, usersFailed: true), .loading)
        XCTAssertEqual(state(operativesLoaded: false), .loading, "not started yet")
        // Can't load: offline, a failed people load, or the roster still empty once the Operatives list answered.
        XCTAssertEqual(state(operativesLoaded: false, isOnline: false), .cannotLoad)
        XCTAssertEqual(state(operativesFailed: true, operativesLoaded: false), .cannotLoad)
        XCTAssertEqual(state(usersFailed: true, rosterCount: 0), .cannotLoad)
        XCTAssertEqual(state(rosterCount: 0), .cannotLoad)
        XCTAssertEqual(P.groupPrefillWaitNote(.loading), "Loading people…")
        XCTAssertEqual(P.groupPrefillWaitNote(.cannotLoad), P.waitingForPeopleStalledNote)
    }

    /// The Operatives list counts as loaded only once it has answered for the open organisation — never merely because
    /// it is not loading (it starts not loading), and never after a company switch until it answers again.
    func testOperativesLoadedMeansAnsweredForThisOrganisation() {
        XCTAssertFalse(OperativeStore.operativesLoaded(isLoading: false, loadedOrganizationId: nil, openOrganizationId: "TEST-ORG"),
                       "not started yet: not loaded")
        XCTAssertFalse(OperativeStore.operativesLoaded(isLoading: true, loadedOrganizationId: "TEST-ORG", openOrganizationId: "TEST-ORG"))
        XCTAssertFalse(OperativeStore.operativesLoaded(isLoading: false, loadedOrganizationId: "TEST-OTHER", openOrganizationId: "TEST-ORG"))
        XCTAssertFalse(OperativeStore.operativesLoaded(isLoading: false, loadedOrganizationId: "TEST-ORG", openOrganizationId: nil))
        XCTAssertTrue(OperativeStore.operativesLoaded(isLoading: false, loadedOrganizationId: "TEST-ORG", openOrganizationId: "test-org"))

        let store = OperativeStore()
        XCTAssertFalse(store.isLoading)
        XCTAssertNil(store.operativesLoadedOrganizationId, "a new store has not loaded")
        XCTAssertFalse(store.operativesLoadedForOpenOrganization)
        store.markOperativesServerSnapshot(organizationId: "TEST-ORG")
        XCTAssertEqual(store.operativesLoadedOrganizationId, "TEST-ORG", "a server answer counts as loaded")
        store.discardInMemoryForOrganizationSwitch()
        XCTAssertNil(store.operativesLoadedOrganizationId, "a company switch needs a new answer")
    }

    func testPendingPersonIsNotMadeAddable() {
        let pending = account("pending", email: "p@x.test", passwordSet: false)
        let live = account("live", email: "l@x.test")
        let people = ScheduleBookablePersonBuilder.build(operatives: [], users: [pending, live], projectId: UUID(), bookings: [])
        XCTAssertFalse(people.contains { $0.userId == "pending" }, "the group edit does not put the pending person on the list")
    }

    func testGroupEditUsesTheSplit() throws {
        let view = try source("Project Planner/Views/ScheduleOperativeView.swift")
        XCTAssertTrue(view.contains("ScheduleEditPrefill.splitGroup("))
        XCTAssertTrue(view.contains("ScheduleEditPrefill.savedGroupId("))
        XCTAssertTrue(view.contains("keptPendingGroupSection"))
    }
}
