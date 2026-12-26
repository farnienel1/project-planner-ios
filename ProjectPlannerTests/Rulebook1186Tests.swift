import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.186.0 on iOS (web hand-off note v1.186.0): a colleague's email is refused, who else has an address, a save
/// whose answer was lost, and a delete that stopped half way. Expected values were checked in node against the packed
/// `canonical-business.js`. The server is played by the tests.
@MainActor
final class Rulebook1186Tests: XCTestCase {
    private let open = "TEST-open"
    private let refused = NSError(domain: FirestoreErrorDomain, code: FirestoreErrorCode.permissionDenied.rawValue)
    private let noSignal = NSError(domain: FirestoreErrorDomain, code: FirestoreErrorCode.unavailable.rawValue)

    private func user(_ id: String, _ firstName: String, email: String) -> AppUser {
        AppUser(
            id: id, email: email, organizationId: open, role: .operative, firstName: firstName, surname: "Lee",
            passwordSet: true, permissions: UserPermissions(manager: false, operativeMode: true)
        )
    }

    private func stored(_ firstName: String, email: String) -> [String: Any] {
        ["firstName": firstName, "surname": "Lee", "email": email, "passwordSet": true, "organizationId": open]
    }

    private func reads(_ documents: [String: [String: Any]], failing: [String: Error] = [:]) -> CompanyAccountsReads {
        CompanyAccountsReads(
            document: { path in
                if let error = failing[path] { throw error }
                return documents[path]
            },
            users: { filters in
                var found: [(id: String, data: [String: Any])] = []
                for path in documents.keys.sorted() where path.hasPrefix("users/") {
                    let data = documents[path] ?? [:]
                    let matches = filters.allSatisfy { filter in (data[filter.field] as? String) == filter.value }
                    if matches { found.append((id: String(path.dropFirst("users/".count)), data: data)) }
                }
                return found
            },
            isRefused: { ($0 as NSError).code == FirestoreErrorCode.permissionDenied.rawValue }
        )
    }

    // MARK: A new email

    func testAColleaguesEmailIsRefused() {
        let sam = user("U-SAM", "Sam", email: "sam@site.example")
        let ann = CompanyAccountsReader.account(id: "U-ANN", data: stored("Ann", email: "ann@site.example"))
        func answer(_ found: CompanyAccountsOnEmail?) -> String? {
            UserStore.newEmailRefusal(for: sam, firstName: "Sam", surname: "Lee", email: "Ann@site.example", found: found)
        }
        XCTAssertNotNil(answer(CompanyAccountsOnEmail(accounts: [ann], emailClaimUserId: "U-ANN")))
        XCTAssertNil(answer(CompanyAccountsOnEmail(accounts: [], emailClaimUserId: nil)), "nobody here has it")
        XCTAssertEqual(
            answer(nil), "Nothing was saved: the new email could not be checked. Check your connection and try again."
        )
    }

    func testARowOfSomebodyWhoSharesTheAddressIsTheirs() {
        let accounts = [
            CompanyAccountsReader.account(id: "U-SAM", data: stored("Sam", email: "team@site.example")),
            CompanyAccountsReader.account(id: "U-ANN", data: stored("Ann", email: "team@site.example")),
        ]
        func belongs(_ firstName: String) -> Bool? {
            CanonicalBusinessEngine.personRosterRowBelongs(
                id: "ROW", data: ["email": "team@site.example", "firstName": firstName, "surname": "Lee"],
                personIds: ["U-SAM"], email: "team@site.example", accounts: accounts, emailClaimUserId: "U-SAM"
            )
        }
        XCTAssertEqual(belongs("Sam"), true)
        XCTAssertEqual(belongs("Ann"), false)
    }

    // MARK: Who has the address

    /// A member the rules hide is still somebody: with the address when the company's claim names them.
    func testAMemberTheRulesHideIsKept() async throws {
        let documents: [String: [String: Any]] = [
            "organizations/\(open)": ["members": ["U-SAM": true, "U-HID": true]],
            "users/U-SAM": stored("Sam", email: "sam@site.example"),
        ]
        let found = try await CompanyAccountsReader.read(
            organizationId: open, email: "sam@site.example", everybody: true, personId: "U-SAM",
            reads: reads(documents, failing: ["users/U-HID": refused])
        )
        XCTAssertEqual(Set(found.accounts.compactMap { $0["id"] as? String }), ["U-SAM", "U-HID"])
        XCTAssertNil(found.emailClaimUserId)
    }

    func testAReadThatFailedIsNeverAnAnswer() async {
        let documents: [String: [String: Any]] = [
            "organizations/\(open)": ["members": ["U-SAM": true, "U-ANN": true]],
            "users/U-SAM": stored("Sam", email: "sam@site.example"),
        ]
        do {
            _ = try await CompanyAccountsReader.read(
                organizationId: open, email: "sam@site.example", everybody: true, personId: "U-SAM",
                reads: reads(documents, failing: ["users/U-ANN": noSignal])
            )
            XCTFail("no signal is not \"nobody\"")
        } catch {
            XCTAssertEqual((error as NSError).code, FirestoreErrorCode.unavailable.rawValue)
        }
    }

    // MARK: A save whose answer was lost

    func testARefusedSecondSendingIsLookedUp() async {
        func outcome(_ copy: ServerCopy) async -> NewRecordOutcome {
            await NewRecordSave.save(
                form: UUID().uuidString, sent: ["note": "A"],
                io: NewRecordSave.IO(write: { _ in throw self.refused }, look: { _ in copy })
            ).outcome
        }
        let same = await outcome(ServerCopy(state: .found, fields: ["note": "A"]))
        let other = await outcome(ServerCopy(state: .found, fields: ["note": "B"]))
        let missing = await outcome(ServerCopy(state: .missing))
        let unreached = await outcome(ServerCopy(state: .unreached))
        XCTAssertEqual(same, .saved)
        XCTAssertEqual(other, .otherSaved)
        XCTAssertEqual(missing, .notSaved)
        XCTAssertEqual(unreached, .unknown)
    }

    /// Pressed again before its answer was seen: the same document. After an answer: a new one.
    func testASecondPressIsTheSameDocument() async {
        let form = UUID().uuidString
        var written: [String] = []
        func press(_ copy: ServerCopy) async -> NewRecordSave.Result {
            await NewRecordSave.save(
                form: form, sent: ["note": "A"],
                io: NewRecordSave.IO(write: { id in written.append(id); throw self.noSignal }, look: { _ in copy })
            )
        }
        _ = await press(ServerCopy(state: .unreached))
        _ = await press(ServerCopy(state: .found, fields: ["note": "A"]))
        _ = await press(ServerCopy(state: .unreached))
        XCTAssertEqual(written.count, 3)
        XCTAssertEqual(written.first, written.dropFirst().first)
        XCTAssertNotEqual(written.first, written.last)
    }

    func testWhatTheLeaveAdjustmentFormSays() {
        func words(_ outcome: NewRecordOutcome, _ days: Double? = nil) -> String? {
            CanonicalBusinessEngine.annualLeaveAdjustmentSaveMessage(outcome: outcome, storedDays: days, kept: false, typedSince: false)
        }
        XCTAssertNil(words(.saved))
        XCTAssertEqual(words(.notSaved), "That adjustment could not be saved.")
        XCTAssertEqual(words(.unknown)?.hasPrefix("It is not known yet whether this adjustment was saved."), true)
        XCTAssertEqual(words(.otherSaved, 3)?.hasPrefix("Your earlier try was saved (+3 days)."), true)
    }

    // MARK: A delete that stopped half way

    private let plan: [[String: Any]] = [
        ["step": "account", "writes": [["op": "delete", "path": "users/U-SAM"]]],
        ["step": "rows", "writes": [["op": "delete", "path": "organizations/TEST-open/managers/M1"]]],
    ]

    private func run(_ io: UserDeleteIO) -> UserDeleteRun {
        UserDeleteRun(userId: "U-SAM", steps: plan, formerRecordSkipped: false, onEmail: nil, io: io)
    }

    func testTheNextPressFinishesTheSamePlan() async throws {
        let key = UUID().uuidString
        var sent: [String] = []
        var signal = false
        let io = UserDeleteIO(
            commit: { writes in
                let path = writes.first?["path"] as? String ?? ""
                sent.append(path)
                if path.contains("managers"), !signal { throw self.noSignal }
            },
            look: { _ in ServerCopy(state: .unreached) },
            lookAtAccount: { ServerCopy(state: .missing) }
        )
        let first = try await UserDeleteRun.start(run(io), key: key)
        XCTAssertTrue(first.gone)
        XCTAssertTrue(first.goneNow)
        XCTAssertEqual(first.left?.steps, ["rows"])
        XCTAssertEqual(first.left?.outcome, "unknown")

        signal = true
        let answer = try await UserDeleteRun.resume(key: key)
        let second = try XCTUnwrap(answer)
        XCTAssertTrue(second.gone)
        XCTAssertFalse(second.goneNow, "what follows a delete is done once")
        XCTAssertNil(second.left)
        XCTAssertEqual(sent, ["users/U-SAM", "organizations/TEST-open/managers/M1", "organizations/TEST-open/managers/M1"])
        let third = try await UserDeleteRun.resume(key: key)
        XCTAssertNil(third)
    }

    /// Only the answer was lost: the second sending is refused, and the account is gone.
    func testALostAnswerIsNotAFailure() async throws {
        let io = UserDeleteIO(
            commit: { writes in
                if writes.first?["path"] as? String == "users/U-SAM" { throw self.refused }
            },
            look: { _ in ServerCopy(state: .missing) },
            lookAtAccount: { ServerCopy(state: .missing) }
        )
        let outcome = try await UserDeleteRun.start(run(io), key: UUID().uuidString)
        XCTAssertTrue(outcome.gone)
        XCTAssertNil(outcome.left)
    }

    func testARefusalWhileThePersonIsStillThereIsSaid() async throws {
        let key = UUID().uuidString
        let io = UserDeleteIO(
            commit: { _ in throw self.refused },
            look: { _ in ServerCopy(state: .found) },
            lookAtAccount: { ServerCopy(state: .found) }
        )
        do {
            _ = try await UserDeleteRun.start(run(io), key: key)
            XCTFail("nothing was deleted")
        } catch {
            XCTAssertEqual((error as NSError).code, FirestoreErrorCode.permissionDenied.rawValue)
        }
        let again = try await UserDeleteRun.resume(key: key)
        XCTAssertNil(again, "the next press plans anew")
    }
}
