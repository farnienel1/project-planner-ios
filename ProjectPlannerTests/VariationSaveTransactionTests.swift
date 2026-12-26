import FirebaseFirestore
import XCTest
@testable import Project_Planner

/// RULEBOOK 1.168.0 §22 "Saving a variation": a new variation reaches `variations/{id}` together with its two copies, its
/// number and place are checked in that same save, and one that has only its copies gets its document at the next change.
/// Before, the document was read first; the security rules refuse a read of one that is not there, so it was never made and
/// nobody was told.
@MainActor
final class VariationSaveTransactionTests: XCTestCase {
    private let earlier = Timestamp(seconds: 1_800_000_000, nanoseconds: 0)
    private let later = Timestamp(seconds: 1_800_000_600, nanoseconds: 0)

    private func copy(_ heading: String, updatedAt: Timestamp, isDeleted: Bool = false) -> [String: Any] {
        [
            "id": "TEST-V1", "parentId": "TEST-JOB", "parentType": "smallWork", "voNumber": "VO-001", "sequence": 1,
            "heading": heading, "status": "open", "isDeleted": isDeleted, "createdAt": earlier, "updatedAt": updatedAt,
            "removedEvidence": [["path": "TEST/path.pdf", "name": "TEST.pdf", "removedBy": "u1", "removedAt": earlier]],
        ]
    }

    private func item(_ heading: String, updatedAt: Timestamp, isDeleted: Bool = false) -> [String: Any] {
        var fields = copy(heading, updatedAt: updatedAt, isDeleted: isDeleted)
        fields["recordType"] = "variationItem"
        fields["organizationId"] = "TEST-ORG"
        return fields
    }

    private func log(_ entries: [[String: Any]]) -> [String: Any] {
        ["recordType": "variationLog", "parentId": "TEST-JOB", "items": entries, "updatedAt": later]
    }

    // MARK: Made from its copies

    func testTheDocumentIsMadeFromTheItemCopyWithoutTheCopysOwnFields() throws {
        let fields = try XCTUnwrap(FirebaseBackend.variationFieldsFromCopies(id: "TEST-V1", log: nil, item: item("From the copy", updatedAt: earlier)))
        XCTAssertEqual(fields["heading"] as? String, "From the copy")
        XCTAssertEqual(fields["parentId"] as? String, "TEST-JOB")
        XCTAssertEqual(fields["parentType"] as? String, "smallWork")
        XCTAssertEqual(fields["isDeleted"] as? Bool, false, "the security rules ask for it")
        XCTAssertNil(fields["recordType"])
        XCTAssertNil(fields["organizationId"])
        XCTAssertEqual((fields["removedEvidence"] as? [[String: Any]])?.count, 1, "a field this app does not edit is kept as stored")
        XCTAssertEqual(fields["createdAt"] as? Timestamp, earlier)
    }

    func testTheNewerCopyIsUsed() throws {
        let fromLog = try XCTUnwrap(FirebaseBackend.variationFieldsFromCopies(
            id: "test-v1", log: log([copy("From the log", updatedAt: later)]), item: item("From the copy", updatedAt: earlier)
        ))
        XCTAssertEqual(fromLog["heading"] as? String, "From the log")
        let fromItem = try XCTUnwrap(FirebaseBackend.variationFieldsFromCopies(
            id: "TEST-V1", log: log([copy("From the log", updatedAt: earlier)]), item: item("From the copy", updatedAt: later)
        ))
        XCTAssertEqual(fromItem["heading"] as? String, "From the copy")
        XCTAssertNil(fromItem["recordType"])
    }

    func testNothingIsMadeWithoutACopyOrFromARemovedOne() {
        XCTAssertNil(FirebaseBackend.variationFieldsFromCopies(id: "TEST-V1", log: nil, item: nil))
        XCTAssertNil(FirebaseBackend.variationFieldsFromCopies(id: "TEST-V2", log: log([copy("Another one", updatedAt: later)]), item: nil))
        XCTAssertNil(FirebaseBackend.variationFieldsFromCopies(id: "TEST-V1", log: nil, item: item("Removed", updatedAt: later, isDeleted: true)))
    }

    // MARK: The number and the place, from the job as it is stored now

    func testTheNumberAndPlaceComeFromTheRulebook() throws {
        var renumbered = LogicFixtures.variation(id: "1", voNumber: "VO-001", sequence: 4)
        renumbered.numberHistory = [VariationNumberHistoryEntry(from: "VO-002", to: "VO-001", at: Date(), byUid: "u1")]
        let free = try XCTUnwrap(CanonicalBusinessEngine.newVariationPlace(voNumber: " VO-003 ", existing: [renumbered]))
        XCTAssertNil(free.error)
        XCTAssertEqual(free.voNumber, "VO-003")
        XCTAssertEqual(free.sequence, 5, "after the last one on the job, not after the last one this screen had")
        let held = try XCTUnwrap(CanonicalBusinessEngine.newVariationPlace(voNumber: "VO-002", existing: [renumbered]))
        XCTAssertEqual(held.error?.contains("VO-002"), true, "a number ever held is refused")
        XCTAssertEqual(try XCTUnwrap(CanonicalBusinessEngine.newVariationPlace(voNumber: "VO-001", existing: [])).sequence, 1)
    }

    // MARK: A document that changed since it was read

    func testACopyKnowsWhetherTheDocumentChanged() {
        let read = StoredDocumentCopy(log([copy("One", updatedAt: earlier)]))
        XCTAssertTrue(read.isSame(as: log([copy("One", updatedAt: earlier)])))
        XCTAssertFalse(read.isSame(as: log([copy("One", updatedAt: later)])), "an entry changed")
        XCTAssertFalse(read.isSame(as: log([copy("One", updatedAt: earlier), copy("Two", updatedAt: earlier)])), "an entry was added")
        XCTAssertFalse(read.isSame(as: nil))
        XCTAssertFalse(StoredDocumentCopy(nil).isSame(as: [:]))
        XCTAssertTrue(StoredDocumentCopy(nil).isSame(as: nil))
    }

    // MARK: What is written, in which order

    private func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private func declaration(_ start: String) throws -> String {
        let text = try source("Project Planner/Core/FirebaseBackend+Variations.swift")
        return String(try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: start, in: text), start))
    }

    func testANewVariationIsWrittenInOneTransactionAndNeverReadsItsOwnDocument() throws {
        let create = try declaration("func runVariationCreate(")
        XCTAssertTrue(create.contains("db.runTransaction"))
        for ref in ["forDocument: mainRef", "forDocument: itemRef", "to: logRef, in: transaction"] {
            XCTAssertTrue(create.contains(ref), ref)
        }
        XCTAssertFalse(create.contains("getDocument(mainRef)"), "the security rules refuse a read of a missing one")
        XCTAssertTrue(create.contains("log.isSame(as: stored)"), "somebody saved meanwhile: the job is read again")
        XCTAssertTrue(create.contains("newVariationPlace("))
        XCTAssertTrue(try declaration("func createVariation(").contains("storedVariationDocuments("))
    }

    func testAnEditIsWrittenInItsThreePlacesTogetherAndARefusalIsShown() throws {
        let save = try declaration("func saveVariation(")
        XCTAssertTrue(save.contains("try await withVariationDocument("))
        XCTAssertFalse(save.contains("Collection write skipped"), "the refusal was only printed")
        let edit = try declaration("func runVariationEdit(")
        for ref in ["mainRef", "itemRef"] {
            XCTAssertTrue(edit.contains("transaction.updateData(write, forDocument: \(ref))"), ref)
        }
        XCTAssertTrue(edit.contains("Self.writeVariationLog(logFields, stored: log, to: logRef, in: transaction)"))
        // Firestore refuses a read after a write in one transaction.
        let lastRead = try XCTUnwrap(edit.range(of: "transaction.getDocument(", options: .backwards))
        let firstWrite = try XCTUnwrap(edit.range(of: "forDocument: mainRef)"))
        XCTAssertLessThan(lastRead.lowerBound, firstWrite.lowerBound)
        let files = try source("Project Planner/Core/FirebaseBackend+Variations.swift")
        XCTAssertTrue(files.contains("let mainOutcome = try await withVariationDocument("), "files on a variation with only its copies")
    }

    // MARK: - Two people in one variation (rulebook 1.198.0 §22)

    private func line(_ id: String, _ trade: String, _ hours: Double) -> [String: Any] {
        ["id": id, "trade": trade, "hours": hours, "operatives": 1, "hoursEach": hours]
    }

    /// Both opened the variation with L1. The other person added L2 and a skip; this one adds L3 and leaves L1 alone.
    func testALineSomebodyElseAddedMeanwhileStays() throws {
        let opened: [String: Any] = ["id": "V1", "heading": "Doors", "labour": [line("L1", "Electrician", 8)], "totalLabourHours": 8.0, "customLines": [[String: Any]]()]
        var stored = opened
        stored["labour"] = [line("L1", "Electrician", 8), line("L2", "Roofer", 5)]
        stored["totalLabourHours"] = 13.0
        stored["customLines"] = [["id": "C1", "name": "Skip", "description": "", "quantity": 1.0, "cost": 200.0] as [String: Any]]
        var next = opened
        next["labour"] = [line("L1", "Electrician", 8), line("L3", "Painter", 7)]
        next["totalLabourHours"] = 15.0

        let write = try XCTUnwrap(CanonicalBusinessEngine.variationWriteFields(opened: opened, next: next, stored: stored))
        XCTAssertEqual(Set(write.keys), ["labour", "totalLabourHours"], "the skip is not theirs to write")
        let labour = try XCTUnwrap(write["labour"] as? [[String: Any]])
        XCTAssertEqual(labour.compactMap { $0["trade"] as? String }, ["Electrician", "Roofer", "Painter"])
        XCTAssertEqual((write["totalLabourHours"] as? NSNumber)?.doubleValue, 20, "the hours follow the merged lines")

        // A line this person took off goes; the other person's stays.
        next["labour"] = [[String: Any]]()
        next["totalLabourHours"] = 0.0
        let removed = try XCTUnwrap(CanonicalBusinessEngine.variationWriteFields(opened: opened, next: next, stored: stored))
        XCTAssertEqual((removed["labour"] as? [[String: Any]])?.compactMap { $0["trade"] as? String }, ["Roofer"])
    }

    /// The sheet is handed the job's live row: what this person took off is worked out from the row it opened with.
    func testTheEditorComparesWithTheVariationItOpened() throws {
        let editor = try source("Project Planner/Views/Variations/VariationEditorSheet.swift")
        XCTAssertTrue(editor.contains("_persistedVariation = State(initialValue: existing)"))
        XCTAssertTrue(editor.contains("let baseline = persistedVariation\n"))
        XCTAssertFalse(editor.contains("persistedVariation = savedNow"), "the others' lines are not on this sheet")
    }

    /// Without a signal nothing changes: the edit waits as the job's log entry in Firestore's own queue, before the
    /// variation itself is asked for.
    func testAnEditWithoutASignalStillWaitsInTheQueue() throws {
        let save = try declaration("func saveVariation(")
        let queued = try XCTUnwrap(save.range(of: "waitsForSignal: true)"))
        let main = try XCTUnwrap(save.range(of: "try await withVariationDocument("))
        XCTAssertLessThan(queued.lowerBound, main.lowerBound)
        let entry = try declaration("func saveVariationToSettingsFallback(")
        XCTAssertTrue(entry.contains("ref.updateData(fields)"))
        XCTAssertTrue(entry.contains("runVariationLogSave("), "with a signal: read and written in one transaction")
    }
}
