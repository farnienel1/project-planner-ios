//
//  InvitationLookup.swift
//  Project Planner
//
//  RULEBOOK 1.31.1 §11, §16 (fourth review B-1, fifth review S-D / S-E): the `invitations` queries the security rules
//  accept. Every list names `organizationId` and `email` (an email-only query is refused for everyone), and an
//  operatives manager's list also names `invitedBy` — they may list only the invitations they sent. `invitedBy` is the
//  sender's users id (web) or sign-in email (iOS), compared by the rules without case against the caller's Auth uid or
//  token email, so an operatives manager asks once per form they may have been stored under, as web
//  `userStore.deleteUser` does.
//
//  RULEBOOK 1.190.0: "Resend sign-up email" is `ResendInvitation` (`pickOpenInvitation`, `resendInvitationPlan`).
//
//  RULEBOOK 1.32.0: the query constraints come from `invitationListConstraints` (this organisation, the email as typed
//  and lower case, and for an operatives manager each sender value), and a refused read is skipped only per
//  `invitationReadErrorIsSkippable` (permission-denied). The writes stay `invitationCreateFields` /
//  `invitationUsedWriteFields` / `userDeleteWrites`.
//

import Foundation
import FirebaseAuth
import FirebaseFirestore

/// One `invitations` query: the equality constraints `invitationListConstraints` returned for it, in order.
nonisolated struct InvitationLookup: Equatable, Hashable, Sendable {
    let constraints: [InvitationQueryConstraint]

    /// The value this query asks for `field` (`organizationId`, `email`, `invitedBy`), or nil when it does not name it.
    func value(of field: String) -> String? {
        constraints.first { $0.field == field }?.value
    }
}

/// No sign-in email and no users id to name as the sender: the rules (`invitationSentByCaller`) would refuse the write.
nonisolated struct InvitationSenderMissingError: LocalizedError, Equatable {
    var errorDescription: String? {
        "Couldn't send the invitation: your sign-in could not be read. Sign out, sign in again and try again."
    }
}

/// The person's invitations could not be read, so nobody knows whether one is open: nothing is sent.
nonisolated struct InvitationReadError: LocalizedError, Equatable {
    var errorDescription: String? {
        "The person's invitation could not be read, so nothing was sent. Check the connection and try again."
    }
}

/// What the invitation queries returned.
nonisolated struct InvitationFetchResult {
    var rows: [QueryDocumentSnapshot] = []
    /// Queries the rules refused (permission denied), skipped.
    var deniedQueries = 0
}

extension InvitationDocument {
    /// The `invitedBy` a new invitation stores (RULEBOOK 1.31.1 hand-off item 3: iOS keeps the sender's email). The
    /// rules compare it with the caller's Auth token email or uid, so it is the sign-in email, else the users id — never
    /// the profile email (it may differ from the sign-in email) and never blank.
    nonisolated static func senderField(authEmail: String?, authUid: String?) throws -> String {
        for candidate in [authEmail, authUid] {
            let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !value.isEmpty { return value }
        }
        throw InvitationSenderMissingError()
    }

    /// `senderField` for the signed-in Auth account.
    @MainActor
    static func signedInSenderField() throws -> String {
        let auth = Auth.auth().currentUser
        return try senderField(authEmail: auth?.email, authUid: auth?.uid)
    }

    /// The sender ids the signed-in account's `invitedBy` may be stored under (read only), handed to
    /// `invitationListConstraints`, which also asks the lower-case form of each email: users id, sign-in email and the
    /// profile email (older iOS invitations stored it). Blank values dropped, duplicates removed, order kept.
    nonisolated static func senderValues(authUid: String?, authEmail: String?, profileEmail: String?) -> [String] {
        let candidates = [authUid, authEmail, profileEmail].map { $0?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        var seen = Set<String>()
        return candidates.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// The queries for the invitations on `email` (as stored or typed, not pre-lowered) in `organizationId`, from
    /// `invitationListConstraints`: an admin (`callerIsAdmin`) gets one per email form; anyone else (an operatives
    /// manager) one per email form and sender value. Empty when the organisation or email is blank, or a non-admin has
    /// no sender id (the rules would refuse it).
    nonisolated static func lookups(
        organizationId: String,
        email: String,
        callerIsAdmin: Bool,
        senders: [String]
    ) -> [InvitationLookup] {
        CanonicalBusinessEngine.invitationListConstraints(
            organizationId: organizationId,
            email: email,
            actorManagesOperatives: !callerIsAdmin,
            senderIds: senders
        )
        .filter { !$0.isEmpty }
        .map { InvitationLookup(constraints: $0) }
    }

    /// Whether the signed-in account lists every invitation on an email (an admin who is not only an operatives
    /// manager). Anyone else names themself as the sender.
    @MainActor
    static func signedInCallerIsAdmin(userStore: UserStore) -> Bool {
        (userStore.currentUser?.isRosterAdmin ?? false) && !userStore.actorManagesOperativesOnly
    }

    /// `lookups` for the signed-in account.
    @MainActor
    static func lookupsForSignedInUser(organizationId: String, email: String, userStore: UserStore) -> [InvitationLookup] {
        let auth = Auth.auth().currentUser
        return lookups(
            organizationId: organizationId,
            email: email,
            callerIsAdmin: signedInCallerIsAdmin(userStore: userStore),
            senders: senderValues(authUid: auth?.uid, authEmail: auth?.email, profileEmail: userStore.currentUser?.email)
        )
    }

    /// `invitationReadErrorIsSkippable` on the error's Firestore code: an invitation read in a clean-up is skipped only
    /// when the rules refused it; any other failure stops the clean-up.
    nonisolated static func readErrorIsSkippable(_ error: Error) -> Bool {
        CanonicalBusinessEngine.invitationReadErrorIsSkippable(code: FirestoreErrorCodeName.of(error))
    }

    /// Runs `lookups` and returns each invitation once. A query the rules refuse is skipped and counted
    /// (`readErrorIsSkippable`); any other error is thrown.
    @MainActor
    static func fetch(
        _ lookups: [InvitationLookup],
        db: Firestore,
        source: FirestoreSource = .default
    ) async throws -> InvitationFetchResult {
        var result = InvitationFetchResult()
        var seen = Set<String>()
        for lookup in lookups {
            guard !lookup.constraints.isEmpty else { continue }
            var query: Query = db.collection("invitations")
            for constraint in lookup.constraints {
                query = query.whereField(constraint.field, isEqualTo: constraint.value)
            }
            do {
                let snapshot = try await query.getDocuments(source: source)
                for document in snapshot.documents where seen.insert(document.documentID).inserted {
                    result.rows.append(document)
                }
            } catch let error where readErrorIsSkippable(error) {
                result.deniedQueries += 1
            }
        }
        return result
    }

    /// One `invitations` document as `pickOpenInvitation` reads it: `createdAt` in milliseconds.
    nonisolated static func openInvitationRow(id: String, data: [String: Any]) -> [String: Any] {
        var fields = FirebaseBackend.firestoreJSON(data) as? [String: Any] ?? [:]
        if let created = data["createdAt"] as? Timestamp {
            fields["createdAt"] = (created.dateValue().timeIntervalSince1970 * 1000).rounded()
        }
        return ["id": id, "data": fields]
    }
}
