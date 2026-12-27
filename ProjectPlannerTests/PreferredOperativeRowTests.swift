import XCTest
@testable import Project_Planner

/// RULEBOOK 1.161.0 §11 `preferredOperativeRow`: an Operatives row switched off on the website ("Keep one row") is
/// never the row the start-up copy and the trade copy write to while the person has an active one, so it is not
/// switched on again. The screens still find the row they found before (guardrail 3: nothing shown goes away).
@MainActor
final class PreferredOperativeRowTests: XCTestCase {
    private let email = "test-fin@example.com"

    private func row(_ documentId: String, email: String, active: Bool = true, qualifications: Int = 0, linkedUserId: String? = nil) -> Operative {
        var operative = Operative(firstName: "TEST-Fin", lastName: "Row", email: email, startDate: Date(timeIntervalSince1970: 0), isActive: active)
        operative.qualifications = Set((0..<qualifications).map { Qualification(id: "TEST-Q\($0)", name: "TEST-Q\($0)") })
        operative.createdAt = Date(timeIntervalSince1970: 1_700_000_000)
        operative.updatedAt = Date(timeIntervalSince1970: 1_700_000_000)
        operative.firestoreDocumentId = documentId
        operative.linkedUserId = linkedUserId
        return operative
    }

    private func person(_ id: String, email: String) -> AppUser {
        AppUser(
            id: id,
            email: email,
            organizationId: "TEST-O",
            role: .operative,
            firstName: "TEST-Fin",
            surname: "Row",
            isActive: true,
            passwordSet: true,
            permissions: UserPermissions(operativeMode: true)
        )
    }

    /// Both orders of the list give the same row.
    private func target(_ rows: [Operative], _ user: AppUser) -> [String?] {
        [rows, rows.reversed()].map { UserStore.syncTargetOperativeRow(for: user, in: $0)?.documentId }
    }

    func testTheSwitchedOffRowIsNeverTheTargetBesideAnActiveOne() {
        let rows = [row("TEST-A-OFF", email: email, active: false, qualifications: 3), row("TEST-B-ON", email: email)]
        XCTAssertEqual(target(rows, person("TEST-U", email: email)), ["TEST-B-ON", "TEST-B-ON"])
    }

    /// Qualifications held only on the switched-off row stay on My qualifications and Settings.
    func testTheScreensStillOpenTheRowTheyOpenedBefore() {
        let rows = [row("TEST-A-OFF", email: email, active: false, qualifications: 3), row("TEST-B-ON", email: email)]
        let shown = OperativeStore.operativeRow(for: person("TEST-U", email: email), in: rows)
        XCTAssertEqual(shown?.documentId, "TEST-A-OFF")
        XCTAssertEqual(shown?.qualifications.count, 3)
        // RULEBOOK 1.188.0 (owner decision 26 Dec, point 85): My Schedule takes the active one, as the website does.
        XCTAssertEqual(
            WorkAccess.signedInOperative(email: email, firstName: nil, surname: nil, operatives: rows)?.documentId, "TEST-B-ON"
        )
    }

    func testTwoRowsAlikeInActiveStateTakeTheOneWithMoreQualificationsThenTheLowestId() {
        let off = [row("TEST-A", email: email, active: false), row("TEST-B", email: email, active: false, qualifications: 1)]
        XCTAssertEqual(target(off, person("TEST-U", email: email)), ["TEST-B", "TEST-B"])
        let level = [row("TEST-B", email: email), row("TEST-A", email: email)]
        XCTAssertEqual(target(level, person("TEST-U", email: email)), ["TEST-A", "TEST-A"])
    }

    func testAPersonWithNoEmailNeverGetsAnotherNoEmailRow() {
        let stranger = row("TEST-STRANGER", email: "")
        let ghost = person("TEST-GHOST", email: "")
        XCTAssertEqual(target([stranger], ghost), [nil, nil])
        let linked = [
            row("TEST-A-OFF", email: "", active: false, linkedUserId: "TEST-GHOST"), stranger,
            row("TEST-B-ON", email: "", linkedUserId: "TEST-GHOST"),
        ]
        XCTAssertEqual(target(linked, ghost), ["TEST-B-ON", "TEST-B-ON"])
    }
}
