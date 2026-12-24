import XCTest
@testable import Project_Planner

/// Review of the timesheet flow (26 Nov): User Timesheets rows open the sheet they list, a save never rewrites a stored
/// `userId`, and the ✕ confirm says who can bring a deleted booking back.
final class TimesheetSheetTargetTests: XCTestCase {
    // MARK: Which document the review screen opens (RULEBOOK 1.66.0 §8)

    func testRowFiledUnderAnotherIdOpensThatId() {
        XCTAssertEqual(
            TimesheetSheetTarget.userId(sheetUserId: "former-invite-id", personId: "auth-uid"),
            "former-invite-id"
        )
    }

    func testRowWithoutSheetIdOpensThePersonsOwnId() {
        XCTAssertEqual(TimesheetSheetTarget.userId(sheetUserId: nil, personId: "auth-uid"), "auth-uid")
        XCTAssertEqual(TimesheetSheetTarget.userId(sheetUserId: "", personId: "auth-uid"), "auth-uid")
        XCTAssertEqual(TimesheetSheetTarget.userId(sheetUserId: "   ", personId: "auth-uid"), "auth-uid")
    }

    func testStoredSheetIdKeepsItsCase() {
        XCTAssertEqual(
            TimesheetSheetTarget.userId(sheetUserId: "6A9632BA-0000-4000-8000-000000000001", personId: "auth-uid"),
            "6A9632BA-0000-4000-8000-000000000001"
        )
    }

    // MARK: A sheet stored under an older document id (fault 83, owner 24 Dec)

    /// The period opened empty, and signing it stored a second timesheet for the same pay run.
    @MainActor
    func testASheetStoredUnderAnOlderIdIsFound() throws {
        let start = "2026-07-01"
        let today = try XCTUnwrap(CanonicalBusinessEngine.timesheetDocumentId(userId: "U1", startDayKey: start))
        let first = try XCTUnwrap(CanonicalBusinessEngine.date(fromDayKey: start))
        let blank: [String: Any] = ["userId": "U1", "weekStartKey": start]
        // Stored without `weekStartKey`: its pay run is read from the start instant.
        let signed: [String: Any] = ["userId": "U1", "weekStart": first.timeIntervalSince1970, "operativeSignedAt": 1_782_900_000]
        let sheets = TimesheetSheetTarget.olderSheets(in: [
            (documentId: today, data: blank),
            (documentId: "timesheet_U1_older-blank", data: blank),
            (documentId: "timesheet_U1_2026-07-01", data: signed),
            (documentId: "timesheet_U1_2026-07-01_rev1", data: signed),
            (documentId: "timesheet_U1_2026-07-16", data: ["userId": "U1", "weekStartKey": "2026-07-16"]),
            (documentId: "payHistory_U1", data: blank),
        ], userId: "U1")
        XCTAssertEqual(sheets.map(\.documentId), ["timesheet_U1_older-blank", "timesheet_U1_2026-07-01", "timesheet_U1_2026-07-16"])
        XCTAssertEqual(TimesheetSheetTarget.olderDocumentId(in: sheets, startDayKey: start), "timesheet_U1_2026-07-01", "the one that was filled in")
        XCTAssertEqual(TimesheetSheetTarget.olderDocumentId(in: sheets, startDayKey: "2026-07-16"), "timesheet_U1_2026-07-16")
        XCTAssertNil(TimesheetSheetTarget.olderDocumentId(in: sheets, startDayKey: "2026-08-01"), "no sheet: it opens as new, as before")
    }

    @MainActor
    func testASaveGoesToTheOlderSheetItWasReadFrom() {
        var stored: [String: Any] = ["__documentId": "timesheet_U1_2026-07-01", "userId": "U1", "weekStartKey": "2026-07-01"]
        XCTAssertEqual(TimesheetSheetTarget.olderCopyId(stored: stored, userId: "U1", startDayKey: "2026-07-01"), "timesheet_U1_2026-07-01")
        XCTAssertNil(TimesheetSheetTarget.olderCopyId(stored: stored, userId: "U2", startDayKey: "2026-07-01"), "another person's")
        XCTAssertNil(TimesheetSheetTarget.olderCopyId(stored: stored, userId: "U1", startDayKey: "2026-07-16"), "another pay run's")
        stored["__documentId"] = "payHistory_U1"
        XCTAssertNil(TimesheetSheetTarget.olderCopyId(stored: stored, userId: "U1", startDayKey: "2026-07-01"))
        XCTAssertNil(TimesheetSheetTarget.olderCopyId(stored: nil, userId: "U1", startDayKey: "2026-07-01"))
    }

    /// Read, live listener, save and export all go through the lookup that finds the older sheet.
    func testEveryReadOfAPayRunLooksForTheOlderSheet() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let backend = try String(contentsOf: root.appendingPathComponent("Project Planner/FirebaseBackend.swift"), encoding: .utf8)
        let direct = backend.components(separatedBy: "loadTimesheetVersionChain(organizationId: organizationId, canonicalRef:").count - 1
        XCTAssertEqual(direct, 2, "only the lookup itself reads one document id")
        XCTAssertTrue(backend.contains("?? TimesheetSheetTarget.olderCopyId(stored: storedDocument, userId: userId, startDayKey: startDayKey)"))
        XCTAssertTrue(backend.contains(".contains(where: { $0.documentId == documentId })"), "export stamps the sheet it prepared")
    }

    // MARK: `userId` on a save (RULEBOOK §16 `timesheetSubjectFiled`)

    func testNewSheetWritesUserId() {
        XCTAssertEqual(TimesheetSheetTarget.userIdWrite(stored: nil, exists: false, userId: "u1"), "u1")
    }

    func testStoredUserIdIsNeverRewritten() {
        XCTAssertNil(TimesheetSheetTarget.userIdWrite(stored: ["userId": "u1"], exists: true, userId: "u1"))
        // Another letter case or another spelling: still left as stored (the rules refuse any change).
        XCTAssertNil(TimesheetSheetTarget.userIdWrite(stored: ["userId": "U1"], exists: true, userId: "u1"))
        XCTAssertNil(TimesheetSheetTarget.userIdWrite(stored: ["userId": "other"], exists: true, userId: "u1"))
        // A blank or null stored value is a stored key: not rewritten either.
        XCTAssertNil(TimesheetSheetTarget.userIdWrite(stored: ["userId": ""], exists: true, userId: "u1"))
        XCTAssertNil(TimesheetSheetTarget.userIdWrite(stored: ["userId": NSNull()], exists: true, userId: "u1"))
    }

    func testExistingSheetWithoutUserIdGetsTheIdItsDocumentNames() {
        XCTAssertEqual(TimesheetSheetTarget.userIdWrite(stored: ["weekStartKey": "2026-11-01"], exists: true, userId: "u1"), "u1")
    }

    func testExistingSheetWhoseStoredCopyIsUnknownWritesNoUserId() {
        XCTAssertNil(TimesheetSheetTarget.userIdWrite(stored: nil, exists: true, userId: "u1"))
    }

    // MARK: ✕ rebook note (RULEBOOK 1.96.0 `viewerCanRebook`)

    func testDeleteConfirmShowsTheRulebookRebookNoteOnlyWhenTheViewerCannotRebook() throws {
        let plan = try XCTUnwrap(CanonicalBusinessEngine.timesheetReviewBookingDelete(bookingId: "B9", collection: "bookings", deletedBy: "TEST-LM"))
        let cannot = try XCTUnwrap(CanonicalBusinessEngine.timesheetReviewDeleteBookingWarning(
            summary: "Mon 23 Nov · J-1042", overtimeLine: false, viewerCanRebook: false
        ))
        let note = try XCTUnwrap(cannot.rebookNote)
        XCTAssertTrue(TimesheetReviewRemoval(warning: cannot, action: .delete(plan)).messageText.contains(note))
        let can = try XCTUnwrap(CanonicalBusinessEngine.timesheetReviewDeleteBookingWarning(
            summary: "Mon 23 Nov · J-1042", overtimeLine: false, viewerCanRebook: true
        ))
        XCTAssertNil(can.rebookNote)
        XCTAssertFalse(TimesheetReviewRemoval(warning: can, action: .delete(plan)).messageText.contains(note))
    }
}
