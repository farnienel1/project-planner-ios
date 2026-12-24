import XCTest
@testable import Project_Planner

/// RULEBOOK 1.158.0 (owner 23 Dec): who deletes a client, what an edit saves and the order of the clients list, through
/// `CanonicalBusinessEngine` and `ProjectStore`.
@MainActor
final class ClientsRulebookTests: XCTestCase {
    private struct Refused: LocalizedError {
        var errorDescription: String? { "Missing or insufficient permissions." }
    }

    private final class Calls {
        var deleted: [String] = []
    }

    private func person(_ role: UserRole, _ permissions: UserPermissions) -> AppUser {
        AppUser(
            id: "TEST-\(role.rawValue)",
            email: "\(role.rawValue)@example.com",
            organizationId: "org-test",
            role: role,
            firstName: "Test",
            surname: "Person",
            permissions: permissions
        )
    }

    private var admin: AppUser { person(.admin, UserPermissions(adminAccess: true)) }
    private var manager: AppUser { person(.manager, UserPermissions(manager: true)) }
    private var operative: AppUser { person(.operative, UserPermissions(operativeMode: true)) }

    private func client(_ name: String) -> Client {
        Client(id: UUID(), name: name, contactPerson: nil, email: nil, phone: nil, address: nil)
    }

    // MARK: Delete client

    func testOnlyAnAdminDeletesAClient() {
        XCTAssertTrue(CanonicalBusinessEngine.canDeleteClient(admin.permissionSubject))
        XCTAssertFalse(CanonicalBusinessEngine.canDeleteClient(manager.permissionSubject))
        XCTAssertFalse(CanonicalBusinessEngine.canDeleteClient(operative.permissionSubject))
        XCTAssertFalse(CanonicalBusinessEngine.canDeleteClient(nil), "never before the person is known")
    }

    func testADeleteByAManagerIsRefusedAndNothingIsSent() async {
        let store = ProjectStore()
        let acme = client("TEST-Acme")
        store.clients = [acme]
        let calls = Calls()
        store.serverClientDelete = { calls.deleted.append($0.name) }
        let refusal = await store.deleteClient(acme, by: manager)
        XCTAssertNotNil(refusal)
        XCTAssertEqual(store.clients, [acme])
        XCTAssertTrue(calls.deleted.isEmpty)
    }

    /// An admin whose home company is another one: the server refuses, the client is back where it was and it is said.
    func testAServerRefusalPutsTheClientBackAndSaysWhy() async {
        let store = ProjectStore()
        let rows = [client("TEST-A"), client("TEST-B"), client("TEST-C")]
        store.clients = rows
        store.serverClientDelete = { _ in throw Refused() }
        let refusal = await store.deleteClient(rows[1], by: admin)
        XCTAssertEqual(refusal, "TEST-B was not deleted: Missing or insufficient permissions.")
        XCTAssertEqual(store.clients, rows)
    }

    func testAConfirmedDeleteLeavesTheList() async {
        let store = ProjectStore()
        let rows = [client("TEST-A"), client("TEST-B")]
        store.clients = rows
        let calls = Calls()
        store.serverClientDelete = { calls.deleted.append($0.name) }
        let refusal = await store.deleteClient(rows[0], by: admin)
        XCTAssertNil(refusal)
        XCTAssertEqual(store.clients, [rows[1]])
        XCTAssertEqual(calls.deleted, ["TEST-A"])
    }
}
