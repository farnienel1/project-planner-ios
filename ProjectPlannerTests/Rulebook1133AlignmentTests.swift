import XCTest
@testable import Project_Planner

/// RULEBOOK 1.133.0 (web / iPhone alignment, group 2, owner decisions 20 Dec) through `CanonicalBusinessEngine`.
/// Expected values are the rulebook's answers (web `lib/canonical`, checked with tsx against 1.133.0).
@MainActor
final class Rulebook1133AlignmentTests: XCTestCase {
    // Row 4 (P155): one set of menu words, the iPhone's; stored company labels are not read.
    func testMenuWordsComeFromTheRulebook() {
        XCTAssertEqual(CanonicalBusinessEngine.menuItemLabel("dashboard_small_works", fallback: "x"), "Small works")
        XCTAssertEqual(CanonicalBusinessEngine.menuItemLabel("dashboard_help", fallback: "x"), "Help & support")
        XCTAssertEqual(CanonicalBusinessEngine.menuItemLabel("dashboard_sub_contractors", fallback: "x"), "Sub contractors")
        XCTAssertEqual(CanonicalBusinessEngine.menuItemLabel("site_audit", fallback: "x"), "Site audit")
        XCTAssertEqual(CanonicalBusinessEngine.menuItemLabel("nope", fallback: "Fallback"), "Fallback")
        XCTAssertEqual(CanonicalBusinessEngine.navigationPageLabel(.subContractors, fallback: "x"), "Sub contractors")
        XCTAssertEqual(CanonicalBusinessEngine.navigationPageLabel(.annualLeave, fallback: "x"), "Annual Leave")
    }

    // Row 4: every iPhone main-menu row keyed to the rulebook keeps the words it showed before 1.133.0.
    func testMainMenuRowWordsUnchanged() {
        for spec in MainMenuCatalog.allRowSpecs() {
            guard let key = CanonicalBusinessEngine.mainMenuRowMenuKeys[spec.id] else { continue }
            XCTAssertEqual(CanonicalBusinessEngine.menuItemLabel(key, fallback: "?"), spec.title, spec.id)
        }
    }

    // Row 6 (P76): a row tied to an account by its stored link counts as that person for the leave check.
    func testLeaveCheckPersonReadsTheRowLink() throws {
        let person = try XCTUnwrap(CanonicalBusinessEngine.leaveCheckPersonForBooking(
            "OP-1",
            accounts: [["id": "U1", "email": "pat@x.com", "formerIds": [String](), "aliasIds": [String]()]],
            operatives: [["id": "OP-1", "email": "other@x.com", "linkedUserId": "U1"]]
        ))
        XCTAssertEqual(person.id, "OP-1")
        XCTAssertEqual(person.userId, "U1")
        XCTAssertEqual(person.operativeIds, ["OP-1", "U1"])
        XCTAssertEqual(person.email, "other@x.com")

        let laid = BookingLeaveConflictInputs.withLeaveCheckPerson(
            BookingLeaveConflictInputs.Person(id: "OP-1"),
            operatives: [],
            users: []
        )
        XCTAssertEqual(laid.id, "OP-1")
    }

    // Review of #370 (P76): a stale row link never pulls in someone else's leave — the rule's userId wins over the
    // raw link, which is used only when the script does not answer.
    func testStaleRowLinkIsNotTrusted() {
        let laid = BookingLeaveConflictInputs.withLeaveCheckPerson(
            BookingLeaveConflictInputs.Person(id: "R"),
            accounts: [
                ["id": "U1", "email": "pat@x.com", "formerIds": [String](), "aliasIds": [String]()],
                ["id": "U2", "email": "sam@x.com", "formerIds": [String](), "aliasIds": [String]()],
            ],
            operativeRows: [["id": "R", "email": "pat@x.com", "linkedUserId": "U2"]],
            rawLinkFallback: "U2"
        )
        XCTAssertEqual(laid.userId, "U1")
        XCTAssertFalse(laid.operativeIds.contains("U2"))
    }

    // Row 4: the tab bar's words come from the rulebook too.
    func testTabWordsComeFromTheRulebook() {
        XCTAssertEqual(CanonicalBusinessEngine.navigationPageLabel(.smallWorks, fallback: "x"), "Small works")
        XCTAssertEqual(CanonicalBusinessEngine.navigationPageLabel(.operatives, fallback: "x"), "Operatives")
        XCTAssertEqual(CanonicalBusinessEngine.navigationPageLabel(.help, fallback: "x"), "Help & support")
    }

    // Row 7 (P29 pt 3): the earlier of the start date and the oldest leave record, else today.
    func testLeaveReportFirstDayKey() {
        XCTAssertEqual(CanonicalBusinessEngine.leaveReportFirstDayKey(
            employmentStartDayKey: "2024-03-01",
            recordStartDayKeys: ["2023-07-10", "2025-01-01"],
            todayDayKey: "2026-12-20"
        ), "2023-07-10")
        XCTAssertEqual(CanonicalBusinessEngine.leaveReportFirstDayKey(
            employmentStartDayKey: nil, recordStartDayKeys: [], todayDayKey: "2026-12-20"
        ), "2026-12-20")
    }

    // Row 8 (P159): "Manager note: …" on any status; nothing for a blank note.
    func testLeaveDecisionNoteText() {
        XCTAssertEqual(CanonicalBusinessEngine.leaveDecisionNoteText(" Crew covered "), "Manager note: Crew covered")
        XCTAssertEqual(CanonicalBusinessEngine.leaveDecisionNoteText("  "), "")
        XCTAssertEqual(CanonicalBusinessEngine.leaveDecisionNoteText(nil), "")
    }

    // Row 9 (P300): a self-booker removes upcoming, not rejected leave; the words and the offline row.
    func testOwnLeaveRowActionAndRemoveWords() {
        let today = "2026-12-20"
        func action(_ status: String, _ end: String, requested: Bool = false, selfBooks: Bool) -> RulebookOwnLeaveRowAction {
            CanonicalBusinessEngine.ownLeaveRowAction(
                status: status, endDayKey: end, cancellationRequested: requested, selfBooks: selfBooks, todayDayKey: today
            )
        }
        XCTAssertEqual(action("approved", "2026-12-22", selfBooks: true), .remove)
        XCTAssertEqual(action("rejected", "2026-12-22", selfBooks: true), .none)
        XCTAssertEqual(action("approved", "2026-12-19", selfBooks: true), .none)
        XCTAssertEqual(action("pending", "2026-12-22", selfBooks: true), .remove)
        XCTAssertEqual(action("approved", "2026-12-22", selfBooks: false), .requestCancellation)
        XCTAssertEqual(action("approved", "2026-12-22", requested: true, selfBooks: false), .none)

        XCTAssertEqual(CanonicalBusinessEngine.ownLeaveRemoveCopy, RulebookOwnLeaveRemoveCopy(
            confirmTitle: "Remove this booking?", confirmLabel: "Remove", keepLabel: "Keep it", removed: "Annual leave removed."
        ))
        XCTAssertEqual(CanonicalBusinessEngine.ownLeaveRemoveOutcomeText(.removed), "Annual leave removed.")
        XCTAssertEqual(
            CanonicalBusinessEngine.ownLeaveRemoveOutcomeText(.pendingSync),
            "Saved on this phone. Pending sync — the server has not confirmed it yet."
        )
        XCTAssertEqual(
            CanonicalBusinessEngine.ownLeaveRemoveOutcomeText(.failed),
            "That annual leave could not be removed. Check the connection and try again."
        )
        XCTAssertEqual(OfflinePolicy.availability(.annualLeaveRemoveOwn), .allowedOffline)
    }
}
