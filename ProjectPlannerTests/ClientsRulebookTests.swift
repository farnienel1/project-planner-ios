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

    // MARK: Edit client

    /// Ann opens a client with no phone, Ben adds one on another device, Ann changes the name: only the name is written.
    func testAnEditWritesOnlyWhatThisPersonChanged() throws {
        let opened = client("TEST-Acme")
        var form = opened
        form.name = "TEST-Acme Ltd"
        let edit = try XCTUnwrap(CanonicalBusinessEngine.clientEditFields(opened: opened, form: form))
        XCTAssertTrue(edit.changed)
        XCTAssertEqual(edit.set, ["name": "TEST-Acme Ltd"], "the phone is not sent")

        var live = opened
        live.phone = "020 7946 0000"
        let shown = edit.applied(to: live)
        XCTAssertEqual(shown.name, "TEST-Acme Ltd")
        XCTAssertEqual(shown.phone, "020 7946 0000", "Ben's number stays")
    }

    func testAnEmptiedBoxIsStoredEmptyAndNothingChangedWritesNothing() throws {
        var opened = client("TEST-Acme")
        opened.phone = "020 7946 0000"
        opened.contactPerson = "TEST-Contact"
        let same = try XCTUnwrap(CanonicalBusinessEngine.clientEditFields(opened: opened, form: opened))
        XCTAssertFalse(same.changed)
        XCTAssertEqual(same.set, [:])

        var form = opened
        form.phone = nil
        let edit = try XCTUnwrap(CanonicalBusinessEngine.clientEditFields(opened: opened, form: form))
        XCTAssertEqual(edit.set, ["phone": ""])
        XCTAssertNil(edit.applied(to: opened).phone)
        XCTAssertEqual(edit.applied(to: opened).contactPerson, "TEST-Contact", "never written")
    }

    /// The save carries the client as typed and as opened, never the row in memory (a colleague's change is in it).
    func testTheSavedEditIsTheFormAgainstTheOpenedClient() throws {
        let opened = client("TEST-Acme")
        var form = opened
        form.name = "TEST-Acme Ltd"
        var live = opened
        live.phone = "020 7946 0000"
        let item = try XCTUnwrap(ProjectStoreChangeSet.updateClient(form, openedAs: opened).clientsToSave(from: [live]).first)
        XCTAssertEqual(item.mode, .update)
        XCTAssertEqual(item.client, form)
        XCTAssertEqual(item.previous, opened)
    }

    func testAnEditOfAClientGoneFromTheListIsRefused() async {
        let store = ProjectStore()
        let gone = client("TEST-Gone")
        let refusal = await store.updateClient(gone, openedAs: gone)
        XCTAssertEqual(refusal, RecordDeletedElsewhereError.message)
    }

    // MARK: The clients list

    func testTheClientsListIsInNameOrderIgnoringCapitals() {
        let rows = ["zed Homes", "Beta", "acme ltd", "Élan"].map { client($0) }
        XCTAssertEqual(CanonicalBusinessEngine.clientsListOrder(rows).map(\.name), ["acme ltd", "Beta", "Élan", "zed Homes"])
        XCTAssertEqual(CanonicalBusinessEngine.clientsListOrder([]), [])
    }

    /// Two clients with one name both stay, in the order of their ids.
    func testTwoClientsWithOneNameBothStay() {
        let first = Client(id: UUID(), name: "Acme", firestoreDocumentId: "C1")
        let second = Client(id: UUID(), name: "ACME", firestoreDocumentId: "C2")
        XCTAssertEqual(CanonicalBusinessEngine.clientsListOrder([second, first]).map(\.documentId), ["C1", "C2"])
    }
}
