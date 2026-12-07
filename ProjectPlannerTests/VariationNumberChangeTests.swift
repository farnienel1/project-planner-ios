import XCTest
import FirebaseFirestore
@testable import Project_Planner

/// RULEBOOK 1.107.0 §22 (owner decision 7 Dec "Build it now"): changing the number of an open variation from the
/// tracker. Every answer comes from the packed rulebook through `CanonicalBusinessEngine`; these tests lock the Swift
/// wrappers, the inputs the screen passes (`Variation.rulebookInput`) and where the action is offered.
@MainActor
final class VariationNumberChangeTests: XCTestCase {
    private let admin = CanonicalBusinessEngine.CanonicalStaffAccountRole(isSuperAdmin: false, isAdmin: true, isManager: false, isOperativeMode: false)
    private let manager = CanonicalBusinessEngine.CanonicalStaffAccountRole(isSuperAdmin: false, isAdmin: false, isManager: true, isOperativeMode: false)

    /// A open VO-001, B open VO-002, C removed VO-003 that was once submitted (status history only), D removed VO-004
    /// never sent, E submitted VO-005.
    private var job: [Variation] {
        var removedSent = LogicFixtures.variation(id: "C", voNumber: "VO-003", sequence: 3, isDeleted: true)
        removedSent.statusHistory = [
            VariationStatusHistoryEntry(status: "submitted", byUid: "u1", byName: "Ada", at: Date(timeIntervalSince1970: 2_000)),
            VariationStatusHistoryEntry(status: "open", byUid: "u1", byName: "Ada", at: Date(timeIntervalSince1970: 3_000)),
        ]
        return [
            LogicFixtures.variation(id: "A", voNumber: "VO-001", sequence: 1),
            LogicFixtures.variation(id: "B", voNumber: "VO-002", sequence: 2),
            removedSent,
            LogicFixtures.variation(id: "D", voNumber: "VO-004", sequence: 4, isDeleted: true),
            LogicFixtures.variation(id: "E", voNumber: "VO-005", sequence: 5, status: .submitted),
        ]
    }

    private func choice(_ typed: String, id: String = "A", role: CanonicalBusinessEngine.CanonicalStaffAccountRole? = nil, managesJob: Bool = false, orderLocked: Bool = false) -> RulebookVariationNumberChoice? {
        CanonicalBusinessEngine.variationNumberChangeChoice(
            typed: typed,
            variationId: id,
            variations: job.map(\.rulebookInput),
            prefix: "VO-",
            padding: 3,
            orderLocked: orderLocked,
            role: role ?? admin,
            managesJob: managesJob
        )
    }

    private func script(_ function: String, _ arguments: [Any]) -> String? {
        CanonicalBusinessEngine.callJSON(function, arguments: arguments) as? String
    }

    /// The packed script is the mirrored one (its version is the manifest's), not pinned to one release.
    func testRulebookIsTheMirroredVersion() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Project Planner/Canonical/canonical-manifest.json")
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let version = try XCTUnwrap(manifest["rulebookVersion"] as? String)
        XCTAssertEqual(CanonicalBusinessEngine.rulebookVersionLabel(), "Rules \(version)")
        // This code needs rulebook 1.109.0 or later (the sent-number question, and the plan keeping a reused number).
        let parts = version.split(separator: ".").map { Int($0) ?? 0 }
        XCTAssertFalse(parts.lexicographicallyPrecedes([1, 109, 0]), "rulebook \(version) is older than 1.109.0")
    }

    // MARK: Choice

    func testTakenNumberIsRefused() {
        XCTAssertEqual(choice("2"), .refused(script("variationNumberTakenMessage", ["VO-002"]) ?? "?"))
    }

    /// RULEBOOK 1.109.0 (owner decision 7 Dec, C646): a number on a removed variation that was sent to the client may
    /// be used again after the sent question (1.107.0 refused it as retired).
    func testNumberOfARemovedVariationThatWasSentNeedsTheSentQuestion() {
        // C is Open and removed now; only its status history says it was submitted, so the wrapper must pass it.
        let question = script("variationNumberReuseSentConfirm", ["VO-003"])
        XCTAssertNotNil(question)
        XCTAssertEqual(choice("3"), .allowed(number: "VO-003", needsConfirm: question))
    }

    /// RULEBOOK 1.109.0: a live variation that was sent, reopened and changed VO-002 → VO-006 — VO-002 may be used again
    /// after the question that names its number now.
    func testNumberOfARenumberedSentVariationNeedsTheSentQuestionNamingItsNumberNow() {
        var sent = LogicFixtures.variation(id: "S", voNumber: "VO-006", sequence: 2)
        sent.statusHistory = [
            VariationStatusHistoryEntry(status: "submitted", byUid: "u1", byName: "Ada", at: Date(timeIntervalSince1970: 2_000)),
            VariationStatusHistoryEntry(status: "open", byUid: "u1", byName: "Ada", at: Date(timeIntervalSince1970: 3_000)),
        ]
        sent.submittedAt = Date(timeIntervalSince1970: 2_000)
        sent.numberHistory = [VariationNumberHistoryEntry(from: "VO-002", to: "VO-006", at: Date(timeIntervalSince1970: 4_000), byUid: "u1")]
        let rows = [LogicFixtures.variation(id: "A", voNumber: "VO-001", sequence: 1), sent]
        let question = script("variationNumberReuseSentConfirm", ["VO-002", "VO-006"])
        XCTAssertEqual(question?.contains("that is now VO-006"), true)
        let choice = CanonicalBusinessEngine.variationNumberChangeChoice(
            typed: "2", variationId: "A", variations: rows.map(\.rulebookInput),
            prefix: "VO-", padding: 3, orderLocked: false, role: admin, managesJob: false
        )
        XCTAssertEqual(choice, .allowed(number: "VO-002", needsConfirm: question))
    }

    func testNumberALiveSubmittedVariationHoldsIsTaken() {
        XCTAssertEqual(choice("5"), .refused(script("variationNumberTakenMessage", ["VO-005"]) ?? "?"))
    }

    func testNumberOfARemovedNeverSentVariationNeedsTheQuestion() {
        let question = script("variationNumberReuseRemovedConfirm", ["VO-004"])
        XCTAssertNotNil(question)
        XCTAssertEqual(choice("vo4"), .allowed(number: "VO-004", needsConfirm: question))
    }

    func testFreeNumberIsAllowedWithoutAQuestion() {
        XCTAssertEqual(choice("9"), .allowed(number: "VO-009", needsConfirm: nil))
    }

    func testRefusalsComeFromTheRulebook() {
        func constant(_ name: String) -> String { CanonicalBusinessEngine.constant(name, as: String.self) ?? "?" }
        XCTAssertEqual(choice(""), .refused(constant("VARIATION_NUMBER_CHANGE_BLANK_MESSAGE")))
        XCTAssertEqual(choice("abc"), .refused(script("variationNumberFormatMessage", ["VO-", 3]) ?? "?"))
        XCTAssertEqual(choice("1"), .refused(constant("VARIATION_NUMBER_CHANGE_UNCHANGED_MESSAGE")))
        XCTAssertEqual(choice("9", id: "E"), .refused(constant("VARIATION_NUMBER_CHANGE_PINNED_MESSAGE")), "submitted keeps its number")
        XCTAssertEqual(choice("9", orderLocked: true), .refused(CanonicalBusinessEngine.variationOrderLockedMessage))
        XCTAssertEqual(choice("9", role: manager, managesJob: false), .refused(constant("VARIATION_NUMBER_CHANGE_NOT_ALLOWED_MESSAGE")))
        XCTAssertEqual(choice("9", role: manager, managesJob: true), .allowed(number: "VO-009", needsConfirm: nil))
    }

    func testTypedNumberIsNormalised() throws {
        let read = try XCTUnwrap(CanonicalBusinessEngine.normalizeVariationNumberInput("4", prefix: "VO-", padding: 3))
        XCTAssertEqual(read.number, "VO-004")
        XCTAssertNil(read.error)
        XCTAssertEqual(CanonicalBusinessEngine.normalizeVariationNumberInput("  ", prefix: "VO-", padding: 3)?.error, "blank")
        XCTAssertEqual(CanonicalBusinessEngine.normalizeVariationNumberInput("X-4", prefix: "VO-", padding: 3)?.error, "format")
    }

    // MARK: Writes

    private func changeWrite(_ stored: [String: Any], _ number: String, _ at: Timestamp, id: String = "A", variations: [Variation] = []) -> (set: [String: Any], clearStaleLockFirst: Bool)?? {
        CanonicalBusinessEngine.variationNumberChangeWriteFields(
            stored: stored, variationId: id, variations: variations.map(\.rulebookInput),
            prefix: "VO-", padding: 3, number: number, at: at, byUid: "u1"
        )
    }

    /// RULEBOOK 1.108.0: VO-003 → VO-011 among open VO-004 (place 2) and VO-005 (place 3) moves to place 3, written as
    /// an Int, and the plan over the result has no pending renumber.
    func testChangedNumberMovesToItsPlaceAndThePlanHasNoChange() throws {
        let rows = [
            LogicFixtures.variation(id: "A", voNumber: "VO-003", sequence: 1),
            LogicFixtures.variation(id: "B", voNumber: "VO-004", sequence: 2),
            LogicFixtures.variation(id: "C", voNumber: "VO-005", sequence: 3),
        ]
        let at = Timestamp(seconds: 5, nanoseconds: 0)
        let stored: [String: Any] = ["voNumber": "VO-003", "status": "open", "sequence": 1, "numberHistory": []]
        let result = try XCTUnwrap(try XCTUnwrap(changeWrite(stored, "VO-011", at, variations: rows)))
        XCTAssertEqual(result.set["voNumber"] as? String, "VO-011")
        let place = try XCTUnwrap(result.set["sequence"])
        XCTAssertTrue(type(of: place) == Int.self, "sequence is written as a Swift Int, never a Double-backed NSNumber")
        XCTAssertEqual(place as? Int, 3)

        var moved = rows
        moved[0].voNumber = "VO-011"
        moved[0].sequence = 3
        moved[0].numberHistory = [VariationNumberHistoryEntry(from: "VO-003", to: "VO-011", at: Date(timeIntervalSince1970: 5), byUid: "u1")]
        let plan = try XCTUnwrap(CanonicalBusinessEngine.variationRenumberPlanChanges(
            rows: moved.map(\.rulebookInput), order: [], prefix: "VO-", padding: 3, orderLocked: false
        ))
        XCTAssertFalse(plan.rows.contains(where: \.changed), "no number change pending after the change")
        XCTAssertEqual(plan.rows.map(\.id), ["B", "C", "A"])
    }

    func testWriteFieldsAddOneHistoryEntryAndTheStamps() throws {
        let at = Timestamp(seconds: 5, nanoseconds: 0)
        let stored: [String: Any] = ["voNumber": "VO-001", "status": "open", "sequence": 1, "numberHistory": []]
        let write = try XCTUnwrap(try XCTUnwrap(changeWrite(stored, "VO-004", at)))
        XCTAssertFalse(write.clearStaleLockFirst)
        XCTAssertEqual(write.set["voNumber"] as? String, "VO-004")
        XCTAssertEqual(write.set["updatedByUid"] as? String, "u1")
        XCTAssertEqual(write.set["updatedFrom"] as? String, "ios")
        XCTAssertEqual(write.set["updatedAt"] as? Timestamp, at)
        XCTAssertNil(write.set["sequence"], "no stored places passed: no place is written")
        let history = try XCTUnwrap(write.set["numberHistory"] as? [[String: Any]])
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history.first?["from"] as? String, "VO-001")
        XCTAssertEqual(history.first?["to"] as? String, "VO-004")
        XCTAssertEqual(history.first?["at"] as? Timestamp, at)

        var locked = stored
        locked["voNumberLocked"] = true
        XCTAssertEqual(changeWrite(locked, "VO-004", at)??.clearStaleLockFirst, true)
        var submitted = stored
        submitted["status"] = "submitted"
        let pinned = try XCTUnwrap(changeWrite(submitted, "VO-004", at))
        XCTAssertNil(pinned, "a submitted variation is never written")
    }

    func testTrackerIsAlwaysWritten() throws {
        let at = Timestamp(seconds: 5, nanoseconds: 0)
        let created = try XCTUnwrap(CanonicalBusinessEngine.variationNumberChangeTrackerWriteFields(stored: nil, parentId: "p1", parentType: "project", actorUid: "u1", at: at))
        XCTAssertTrue(created.create)
        XCTAssertEqual(created.fields["prefix"] as? String, "VO-")
        XCTAssertEqual((created.fields["version"] as? NSNumber)?.intValue, 1)
        let updated = try XCTUnwrap(CanonicalBusinessEngine.variationNumberChangeTrackerWriteFields(
            stored: ["version": 2, "prefix": "VO-", "lockedByUid": "x"], parentId: "p1", parentType: "project", actorUid: "u1", at: at
        ))
        XCTAssertFalse(updated.create)
        XCTAssertEqual((updated.fields["version"] as? NSNumber)?.intValue, 3)
        XCTAssertTrue(updated.fields["lockedByUid"] is FieldValue, "the old editing lock is removed")
    }

    // MARK: Plan input (1.107.0: every variation passes statusHistory / submittedAt / closedAt)

    func testRulebookInputCarriesWhatShowsAVariationWasSent() {
        let submitted = LogicFixtures.variation(id: "E", voNumber: "VO-005", sequence: 5, status: .submitted)
        let input = submitted.rulebookInput
        XCTAssertEqual((input["submittedAt"] as? NSNumber)?.doubleValue, 1_000_000)
        XCTAssertNil(input["closedAt"])
        XCTAssertNotNil(input["statusHistory"] as? [[String: Any]])
        let removedSent = job[2].rulebookInput
        XCTAssertEqual((removedSent["statusHistory"] as? [[String: Any]])?.compactMap { $0["status"] as? String }, ["submitted", "open"])
    }

    func testReopenedOnceSentVariationKeepsItsNumberWhenDragged() throws {
        var reopened = LogicFixtures.variation(id: "A", voNumber: "VO-001", sequence: 1)
        reopened.statusHistory = [
            VariationStatusHistoryEntry(status: "submitted", byUid: "u1", byName: "Ada", at: Date(timeIntervalSince1970: 2_000)),
            VariationStatusHistoryEntry(status: "open", byUid: "u1", byName: "Ada", at: Date(timeIntervalSince1970: 3_000)),
        ]
        let rows = [
            reopened,
            LogicFixtures.variation(id: "B", voNumber: "VO-002", sequence: 2),
            LogicFixtures.variation(id: "C", voNumber: "VO-003", sequence: 3),
        ].map(\.rulebookInput)
        let plan = try XCTUnwrap(CanonicalBusinessEngine.variationRenumberPlanChanges(
            rows: rows, order: ["B", "C", "A"], prefix: "VO-", padding: 3, orderLocked: false
        ))
        XCTAssertEqual(plan.rows.map(\.id), ["B", "C", "A"])
        XCTAssertEqual(plan.rows.first(where: { $0.id == "A" })?.to, "VO-001")
    }

    // MARK: Plan after a sent number is reused (RULEBOOK 1.109.0, owner case C646)

    /// W removed Submitted VO-002; X open, changed VO-003 → VO-002; Y open VO-004.
    private var c646: [Variation] {
        let removedSent = LogicFixtures.variation(id: "W", voNumber: "VO-002", sequence: 1, status: .submitted, isDeleted: true)
        var reused = LogicFixtures.variation(id: "X", voNumber: "VO-002", sequence: 2)
        reused.numberHistory = [VariationNumberHistoryEntry(from: "VO-003", to: "VO-002", at: Date(timeIntervalSince1970: 5), byUid: "u1")]
        return [removedSent, reused, LogicFixtures.variation(id: "Y", voNumber: "VO-004", sequence: 3)]
    }

    func testPlanAfterReusingASentNumberHasNoChange() throws {
        let plan = try XCTUnwrap(CanonicalBusinessEngine.variationRenumberPlanChanges(
            rows: c646.map(\.rulebookInput), order: [], prefix: "VO-", padding: 3, orderLocked: false
        ))
        XCTAssertFalse(plan.rows.contains(where: \.changed))
        XCTAssertTrue(plan.changes.allSatisfy { $0.from == $0.to }, "no number change is saved by the next drag")
        XCTAssertEqual(plan.rows.first(where: { $0.id == "X" })?.to, "VO-002")
    }

    func testOlderDuplicateOfAReusedNumberIsStillMoved() throws {
        let rows = c646 + [LogicFixtures.variation(id: "Z", voNumber: "VO-002", sequence: 4)]
        let plan = try XCTUnwrap(CanonicalBusinessEngine.variationRenumberPlanChanges(
            rows: rows.map(\.rulebookInput), order: [], prefix: "VO-", padding: 3, orderLocked: false
        ))
        XCTAssertEqual(plan.rows.first(where: { $0.id == "X" })?.to, "VO-002", "X keeps the number its own change gave it")
        let duplicate = try XCTUnwrap(plan.rows.first(where: { $0.id == "Z" }))
        XCTAssertTrue(duplicate.changed)
        XCTAssertNotEqual(duplicate.to, "VO-002")
    }

    // MARK: Screen

    func testChangeNumberIsOfferedOnlyOnMovableRows() {
        XCTAssertTrue(VariationTrackerView.offersNumberChange(movable: true, orderPending: false, busy: false))
        XCTAssertFalse(VariationTrackerView.offersNumberChange(movable: false, orderPending: false, busy: false), "pinned, locked, offline or not allowed")
        XCTAssertFalse(VariationTrackerView.offersNumberChange(movable: true, orderPending: true, busy: false), "an unsaved drag")
        XCTAssertFalse(VariationTrackerView.offersNumberChange(movable: true, orderPending: false, busy: true))
    }

    func testWordingConstantsComeFromTheRulebook() {
        XCTAssertEqual(CanonicalBusinessEngine.variationNumberChangeButtonLabel, "Change number")
        XCTAssertEqual(CanonicalBusinessEngine.variationNumberReuseConfirmButtonLabel, "Use it again")
        XCTAssertFalse(CanonicalBusinessEngine.variationTrackerNumberNote.isEmpty)
        XCTAssertFalse(CanonicalBusinessEngine.variationNumberHelpText.isEmpty)
        XCTAssertFalse(CanonicalBusinessEngine.variationRemoveNumberText.isEmpty)
        XCTAssertTrue(CanonicalBusinessEngine.variationRemoveConfirmText(voNumber: "VO-003").hasPrefix("Remove VO-003?"))
    }
}
