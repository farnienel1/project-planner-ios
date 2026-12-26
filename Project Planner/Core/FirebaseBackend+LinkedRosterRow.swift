//
//  FirebaseBackend+LinkedRosterRow.swift
//  Project Planner
//
//  The reads and the one write of the rulebook 1.113 profile → own Operatives row copy (`linkedRosterRowFor`,
//  `linkedRosterRowProfileFields`; `UserStore.copyProfileToLinkedOperativeRow`). Same documents and fields as web
//  `userStore.syncLinkedOperative`. Nothing is decided here.
//

import Foundation
import FirebaseAuth
@preconcurrency import FirebaseFirestore

extension FirebaseBackend {
    /// Web `linkedRowEmailClaims`: `organizations/{orgId}/userEmails/{email}.userId` for each email (lower case). A
    /// claim that cannot be read is left out; when none could be read, nil (the rulebook then reads the claim from the
    /// users documents).
    func linkedRowEmailClaims(organizationId: String, emails: [String]) async -> [String: String]? {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty, !emails.isEmpty else { return nil }
        var claims: [String: String] = [:]
        var readAny = false
        for email in emails {
            do {
                let snapshot = try await db.collection("organizations").document(orgId)
                    .collection("userEmails").document(email).getDocument()
                readAny = true
                let userId = snapshot.exists
                    ? ((snapshot.data()?["userId"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    : ""
                if !userId.isEmpty { claims[email] = userId }
            } catch {
                print("🔥🔥🔥 DEBUG: email claim read skipped for linked row: \(error.localizedDescription)")
            }
        }
        return readAny ? claims : nil
    }

    /// Web `emailsGivenHere`: the emails that are `userId`'s by this company's own claims (`userEmails`). A company can have
    /// given somebody of another company one that is not their account's.
    func emailsGivenHere(organizationId: String, userId: String) async -> [String] {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty, !userId.isEmpty,
              let claims = try? await db.collection("organizations").document(orgId).collection("userEmails")
                  .whereField("userId", isEqualTo: userId).getDocuments() else { return [] }
        return claims.documents.map(\.documentID)
    }

    /// `organizations/{orgId}/operatives/{rowId}` as stored (Firestore values made JSON for the rulebook), or nil when
    /// the row is gone (a profile save never creates it again, RULEBOOK §1).
    func storedOperativeRow(organizationId: String, rowId: String) async throws -> [String: Any]? {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty, !rowId.isEmpty else { return nil }
        let snapshot = try await db.collection("organizations").document(orgId)
            .collection("operatives").document(rowId).getDocument()
        guard snapshot.exists, let data = snapshot.data() else { return nil }
        return Self.firestoreJSON(data) as? [String: Any]
    }

    /// One `updateData` on the row: the rulebook's `set`, a `FieldValue.delete()` for each `remove` (and for a `null`
    /// in `set`), plus write metadata.
    func applyLinkedOperativeRowWrite(organizationId: String, rowId: String, write: RulebookLinkedRosterRowWrite) async throws {
        let orgId = normalizedOrganizationId(organizationId)
        guard !orgId.isEmpty, !rowId.isEmpty, !write.isEmpty else { return }
        var fields: [String: Any] = [:]
        for (key, value) in write.set {
            fields[key] = value is NSNull ? FieldValue.delete() : value
        }
        for key in write.remove { fields[key] = FieldValue.delete() }
        try await db.collection("organizations").document(orgId)
            .collection("operatives").document(rowId)
            .updateData(WriteMetadata.stamped(fields, userId: auth.currentUser?.uid))
    }
}
