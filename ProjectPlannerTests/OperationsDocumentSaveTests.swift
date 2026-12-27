//
//  OperationsDocumentSaveTests.swift
//  ProjectPlannerTests
//
//  Tasks, wholesalers, site audits, subcontractors and pay profiles are saved by `writeOperationsDocument`: the document is
//  read, the rulebook works out the save, and it is written. Two people saving the same document at once: the second save
//  was worked out from the copy of before the first one, so a tick or a contact of the first person was gone.
//

import FirebaseFirestore
import XCTest
@testable import Project_Planner

final class OperationsDocumentSaveTests: XCTestCase {

    private func declaration(_ start: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Project Planner/FirebaseBackend.swift"), encoding: .utf8)
        return String(try XCTUnwrap(AddUserSavedDataGuardTests.declaration(startingAt: start, in: text), start))
    }

    /// The copy the save was worked out from is compared in the transaction that writes it; when somebody saved since,
    /// the save is worked out again from theirs.
    func testTheSaveIsWrittenOnlyOverTheCopyItWasWorkedOutFrom() throws {
        let save = try declaration("func writeOperationsDocument(")
        let read = try XCTUnwrap(save.range(of: "getDocument(source: .server)"), "without a signal it fails at once, as before")
        let asked = try XCTUnwrap(save.range(of: "try makePayload(stored.data)"))
        let written = try XCTUnwrap(save.range(of: "commitOperationsWrite("))
        XCTAssertLessThan(read.lowerBound, asked.lowerBound)
        XCTAssertLessThan(asked.lowerBound, written.lowerBound)
        XCTAssertTrue(save.contains("stored = now"))
        for direct in ["ref.setData(", "ref.updateData("] {
            XCTAssertFalse(save.contains(direct), "\(direct) writes over what somebody saved meanwhile")
        }

        let commit = try declaration("func commitOperationsWrite(")
        let compared = try XCTUnwrap(commit.range(of: "stored.isSame(as: now)"))
        let first = try XCTUnwrap(commit.range(of: "transaction.setData("))
        XCTAssertTrue(commit.contains("db.runTransaction"))
        XCTAssertLessThan(compared.lowerBound, first.lowerBound)
    }

    /// Two ticks on one task: worked out from the first person's stored copy, both stay.
    func testASaveWorkedOutAgainKeepsTheOtherPersonsChange() throws {
        let opened: [String: Any] = ["title": "Doors", "priority": "Low", "details": "Old"]
        let mine = opened.merging(["priority": "High"]) { $1 }
        let theirs = opened.merging(["details": "New"]) { $1 }
        XCTAssertFalse(StoredDocumentCopy(opened).isSame(as: theirs))
        let first = try XCTUnwrap(CanonicalBusinessEngine.taskEditFields(stored: opened, opened: opened, next: mine))
        let again = try XCTUnwrap(CanonicalBusinessEngine.taskEditFields(stored: theirs, opened: opened, next: mine))
        for edit in [first, again] {
            XCTAssertEqual(edit.fields["priority"] as? String, "High")
        }
        let write = try XCTUnwrap(CanonicalBusinessEngine.peopleDocumentWrite("taskWriteFields", before: theirs, next: again.fields))
        XCTAssertFalse(write.setKeys.contains("details"), "the other person's text is not written back")
    }
}
