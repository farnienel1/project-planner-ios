import FirebaseFirestore
import Foundation

/// RULEBOOK 1.190.0 §11 "Resend sign-up email": the person's open invitation goes out again. Only when there is none is a new
/// one made (`resendInvitationPlan`): never for somebody who has already signed up, also with an account from another company,
/// and never by somebody who cannot see every invitation of the company. Everything is read from the server.
enum ResendInvitation {
    nonisolated struct Row {
        let id: String
        let data: [String: Any]
    }

    /// Nothing was sent; `message` is the rulebook's sentence.
    nonisolated struct Refused: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    /// The line under the button when nothing was sent. A refusal is a whole sentence of its own.
    static func failureText(_ error: Error) -> String {
        error is Refused ? "❌ \(error.localizedDescription)" : "❌ Error: \(error.localizedDescription)"
    }

    nonisolated enum Plan {
        case resend(id: String)
        /// The whole new `invitations/{id}` (`invitationCreateFields`), from the pending person as stored now.
        case create(fields: [String: Any])
        case refuse(message: String)
    }

    /// `resendInvitationPlan`. Nil when the script did not answer.
    nonisolated static func plan(
        invitations: [Row],
        seesAll: Bool,
        everythingRead: Bool,
        person: Row?,
        accounts: [Row],
        organizationId: String,
        invitedBy: String,
        createdAt: Any
    ) -> Plan? {
        let token = "__createdAt__"
        func rows(_ rows: [Row]) -> [[String: Any]] { rows.map { InvitationDocument.openInvitationRow(id: $0.id, data: $0.data) } }
        let input: [String: Any] = [
            "invitations": rows(invitations),
            "seesAll": seesAll,
            "everythingRead": everythingRead,
            "person": RulebookJSON.orNull(person.flatMap { rows([$0]).first }),
            "accounts": rows(accounts),
            "organizationId": organizationId,
            "invitedBy": invitedBy,
            "createdAt": token,
        ]
        guard let answer = CanonicalBusinessEngine.callJSON("resendInvitationPlan", arguments: [input]) as? [String: Any] else { return nil }
        switch answer["action"] as? String {
        case "resend":
            return ((answer["invitation"] as? [String: Any])?["id"] as? String).map { .resend(id: $0) }
        case "create":
            guard var fields = answer["fields"] as? [String: Any] else { return nil }
            fields["createdAt"] = createdAt
            return .create(fields: fields)
        case "refuse":
            return (answer["message"] as? String).map { .refuse(message: $0) }
        default:
            return nil
        }
    }

    /// The invitation to send to `person`: the open one, else a new one. Throws the words to show when neither can go out.
    static func invitationId(for person: AppUser, organizationId: String, userStore: UserStore) async throws -> String {
        let email = person.email.trimmingCharacters(in: .whitespacesAndNewlines)
        let lookups = InvitationDocument.lookupsForSignedInUser(organizationId: organizationId, email: email, userStore: userStore)
        let sent: InvitationFetchResult
        do {
            sent = try await InvitationDocument.fetch(lookups, db: Firestore.firestore(), source: .server)
        } catch {
            throw InvitationReadError()
        }
        let invitations = sent.rows.map { Row(id: $0.documentID, data: $0.data()) }
        if let open = CanonicalBusinessEngine.pickOpenInvitation(invitations.map { InvitationDocument.openInvitationRow(id: $0.id, data: $0.data) }) {
            return open
        }
        let pending: UserRead
        let accounts: (rows: [Row], read: Bool)
        do {
            pending = try await readUser(person.id)
            accounts = try await readAccounts(email: email, organizationId: organizationId, roster: userStore.organizationUsers)
        } catch {
            throw InvitationReadError()
        }
        guard let answer = plan(
            invitations: invitations,
            seesAll: InvitationDocument.signedInCallerIsAdmin(userStore: userStore),
            everythingRead: !lookups.isEmpty && sent.deniedQueries == 0 && accounts.read,
            person: pending.row,
            accounts: accounts.rows,
            organizationId: organizationId,
            // RULEBOOK 1.31.1 §16 `invitationSentByCaller`: the sign-in email (else uid), never blank.
            invitedBy: try InvitationDocument.signedInSenderField(),
            createdAt: Timestamp(date: Date())
        ) else { throw CanonicalWriteUnavailableError(function: "resendInvitationPlan") }
        switch answer {
        case .resend(let id): return id
        case .refuse(let message): throw Refused(message: message)
        case .create(let fields): return try await create(fields, organizationId: organizationId, userStore: userStore)
        }
    }

    /// RULEBOOK 1.12.0 §11 `invitationIsOperativeOnly`: the invitation written is checked against the inviter's level in THIS
    /// organisation; when that level cannot be read nothing is written. An unanswered save is never sent twice: the next press
    /// finds the invitation if it arrived.
    private static func create(_ fields: [String: Any], organizationId: String, userStore: UserStore) async throws -> String {
        let inviterIsAdmin = try await userStore.requireInviterIsAdmin(organizationId: organizationId)
        try InvitationDocument.requireAllowed(fields, inviterIsAdmin: inviterIsAdmin)
        let ref = Firestore.firestore().collection("invitations").document(UUID().uuidString)
        do {
            try await FirestoreWriteAck.run { try await ref.setData(fields) }
        } catch {
            throw Refused(message: newInvitationMessage(FirestoreWriteAck.isPendingInSDK(error) ? "unknown" : "notSaved"))
        }
        return ref.documentID
    }

    /// `newInvitationMessage(outcome)`: what is said when the new invitation was not made, or that is not known yet.
    nonisolated static func newInvitationMessage(_ outcome: String) -> String {
        CanonicalBusinessEngine.callJSON("newInvitationMessage", arguments: [outcome]) as? String
            ?? "The new invitation could not be made, so no email was sent. Try again."
    }

    /// A `users` document as the server has it. `refused`: the rules do not show it.
    private struct UserRead {
        var row: Row?
        var refused = false
    }

    private static func readUser(_ id: String) async throws -> UserRead {
        do {
            let snapshot = try await Firestore.firestore().collection("users").document(id).getDocument(source: .server)
            return UserRead(row: snapshot.data().map { Row(id: id, data: $0) })
        } catch let error where InvitationDocument.readErrorIsSkippable(error) {
            return UserRead(row: nil, refused: true)
        }
    }

    /// Everybody with this email in the company: its own users, and the people in its `members` list whose account belongs to
    /// another company. `read`: none was refused.
    private static func readAccounts(email: String, organizationId: String, roster: [AppUser]) async throws -> (rows: [Row], read: Bool) {
        guard let lookup = FirebaseBackend.inviteEmailUsersQuery(organizationId: organizationId, email: email) else { return ([], false) }
        let db = Firestore.firestore()
        let own = try await db.collection("users")
            .whereField("email", isEqualTo: lookup.email)
            .whereField("organizationId", isEqualTo: lookup.organizationId)
            .getDocuments(source: .server)
        var rows = own.documents.map { Row(id: $0.documentID, data: $0.data()) }
        let organization = try await db.collection("organizations").document(lookup.organizationId).getDocument(source: .server)
        let members = (organization.data()?["members"] as? [String: Any]).map { Array($0.keys) } ?? []
        var read = true
        for id in membersToRead(members, found: rows.map(\.id), roster: roster.map { ($0.id, $0.email) }, email: lookup.email) {
            let answer = try await readUser(id)
            if answer.refused { read = false }
            if let row = answer.row, sameEmail(row.data["email"] as? String, lookup.email) { rows.append(row) }
        }
        return (rows, read)
    }

    nonisolated private static func sameEmail(_ email: String?, _ other: String) -> Bool {
        (email ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == other
    }

    /// The members whose account is still to be read: not one just found, and not one this phone knows with another email.
    nonisolated static func membersToRead(_ members: [String], found: [String], roster: [(id: String, email: String)], email: String) -> [String] {
        let known = Set(found).union(roster.filter { !sameEmail($0.email, email) }.map(\.id))
        return members.filter { !known.contains($0) }.sorted()
    }
}
