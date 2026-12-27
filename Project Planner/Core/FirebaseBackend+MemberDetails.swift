//
//  FirebaseBackend+MemberDetails.swift
//  Project Planner
//
//  RULEBOOK 1.195.0 §11, §14 `memberDetailsWrites`: what a save writes of somebody whose own company is another one. The
//  details go on the open company's record of them (`organizations/{orgId}/memberDetails/{uid}`) and leave the save of
//  `users/{uid}`; nothing left there means that document is not written, its metadata neither. Every writer of a detail in
//  `FirebaseBackend` sends its partial update through here. For somebody of the open company it is the same update of
//  `users/{uid}` as always.
//

import Foundation
import FirebaseAuth
import FirebaseFirestore

/// `memberDetailsWrites` with the native Firestore values of the partial update it was asked about.
struct MemberDetailsSplit {
    /// What is left for `users/{uid}`.
    var account: [String: Any]
    /// The merge into the open company's record; nil when no detail changes.
    var record: (path: String, fields: [String: Any])?
    /// Details this writer may not change here.
    var refused: [String]
}

extension CanonicalBusinessEngine {
    /// `memberDetailsWrites({ organizationId, homeOrganizationId, userId, set, remove, writer })`. `payload` is a partial
    /// update of `users/{uid}`; the script sees plain values, and a field with a Firestore instruction (delete it, the
    /// server's time) as one of `remove`: it only says where each field goes. Nil when the script did not answer.
    static func memberDetailsWrites(
        organizationId: String,
        homeOrganizationId: String?,
        userId: String,
        payload: [String: Any],
        writerUserId: String?,
        writerIsAdmin: Bool
    ) -> MemberDetailsSplit? {
        let instructions = payload.filter { $0.value is FieldValue }
        let input: [String: Any] = [
            "organizationId": organizationId,
            "homeOrganizationId": RulebookJSON.orNull(homeOrganizationId),
            "userId": userId,
            "set": peopleDocumentJSON(payload.filter { !($0.value is FieldValue) }),
            "remove": instructions.keys.sorted(),
            "writer": ["userId": writerUserId ?? "", "isAdmin": writerIsAdmin, "platform": "ios"] as [String: Any],
        ]
        func fields(_ write: [String: Any]) -> [String: Any] {
            var out: [String: Any] = [:]
            for (key, value) in write["set"] as? [String: Any] ?? [:] { out[key] = payload[key] ?? value }
            for key in write["remove"] as? [String] ?? [] { out[key] = payload[key] ?? FieldValue.delete() }
            for key in write["serverTimeFields"] as? [String] ?? [] { out[key] = FieldValue.serverTimestamp() }
            return out
        }
        guard let answer = callJSON("memberDetailsWrites", arguments: [input]) as? [String: Any],
              let account = answer["account"] as? [String: Any] else { return nil }
        var split = MemberDetailsSplit(account: fields(account), record: nil, refused: answer["refused"] as? [String] ?? [])
        if let record = answer["record"] as? [String: Any], let path = record["path"] as? String {
            split.record = (path, fields(record))
        }
        return split
    }
}

/// The company a save about a person began in. The writes of their details, name, rate and line manager ask which company is
/// open at that moment; after a switch in the middle of the save they are refused, never put into the next company.
nonisolated enum PersonSave {
    @TaskLocal static var organizationId: String?

    struct OtherCompanyOpened: LocalizedError {
        var errorDescription: String? { "You opened another organisation before this was saved. Go back and check this person." }
    }
}

extension FirebaseBackend {
    /// The company the account of `userId` names: as it opened on this phone, or as on the people list, else read now.
    func homeOrganizationForDetails(userId: String) async -> String? {
        if userId == auth.currentUser?.uid, let shared = sharedUserOrganizationId, !shared.isEmpty { return shared }
        let key = userId.lowercased()
        if let row = RulebookRosterSnapshot.users.first(where: { $0.id.lowercased() == key }) { return row.storedOrganizationId }
        return await homeOrganizationForNameEdit(userId: userId, known: nil)
    }

    /// Refuses a step of a save about a person once another company than the one it began in is open (`PersonSave`).
    func checkPersonSaveCompany() throws {
        guard let began = PersonSave.organizationId else { return }
        guard organizationIdsMatch(began, currentOrganization?.firestoreDocumentId) else { throw PersonSave.OtherCompanyOpened() }
    }

    /// The split of a partial update of `users/{userId}` for the open company; nil when their own company is the open one, or
    /// none is stored: the update stays as it is.
    func memberDetailsSplit(userId: String, homeOrganizationId home: String?, payload: [String: Any]) throws -> MemberDetailsSplit? {
        try checkPersonSaveCompany()
        guard let open = currentOrganization?.firestoreDocumentId,
              OtherCompanyPay.isVisitor(home: home, organizationId: open) else { return nil }
        guard let split = CanonicalBusinessEngine.memberDetailsWrites(
            organizationId: open, homeOrganizationId: home, userId: userId, payload: payload,
            writerUserId: auth.currentUser?.uid, writerIsAdmin: (payReader ?? deviceSessionProfile)?.isRosterAdmin ?? false
        ) else { throw CanonicalWriteUnavailableError(function: "memberDetailsWrites") }
        return split
    }

    /// Why nothing of `split` is saved: details that were not read (what is not there could not be told from what is
    /// empty), or ones this person may not change here (`homeCompanyEditRefusal`). Nil when it goes on.
    func memberDetailsRefusal(_ split: MemberDetailsSplit, userId: String, homeOrganizationId home: String?) -> String? {
        let open = currentOrganization?.firestoreDocumentId ?? ""
        if split.record != nil, OtherCompanyDetails.held.answer(organizationId: open, userId: userId).read != .loaded {
            return CanonicalBusinessEngine.memberDetailsNotLoadedMessage
        }
        guard !split.refused.isEmpty else { return nil }
        let key = userId.lowercased()
        return CanonicalBusinessEngine.homeCompanyEditRefusal(
            organizationId: open,
            homeOrganizationId: home,
            changedFields: split.refused,
            firstName: RulebookRosterSnapshot.users.first { $0.id.lowercased() == key }?.firstName ?? "",
            privatePay: SecuritySwitchContext.privatePay,
            isSelf: userId == auth.currentUser?.uid
        )
    }

    /// `memberDetailsSplit`, refused as `memberDetailsRefusal` says.
    func memberDetailsRoute(userId: String, payload: [String: Any]) async throws -> MemberDetailsSplit? {
        let home = await homeOrganizationForDetails(userId: userId)
        guard let split = try memberDetailsSplit(userId: userId, homeOrganizationId: home, payload: payload) else { return nil }
        if let refusal = memberDetailsRefusal(split, userId: userId, homeOrganizationId: home) {
            throw NSError(domain: "FirebaseBackend", code: 403, userInfo: [NSLocalizedDescriptionKey: refusal])
        }
        return split
    }

    /// The one partial update of `users/{userId}` that can hold a detail: as given for somebody of the open company, else
    /// the open company's record, with what is left for the account in the same batch.
    func updateUserFields(userId: String, _ payload: [String: Any]) async throws {
        let ref = db.collection("users").document(userId)
        guard let split = try await memberDetailsRoute(userId: userId, payload: payload) else {
            try await ref.updateData(payload)
            return
        }
        let batch = db.batch()
        if addMemberDetails(split, to: batch, userId: userId) { try await batch.commit() }
    }

    /// Adds `split` to `batch`; false when there is nothing to write.
    @discardableResult
    func addMemberDetails(_ split: MemberDetailsSplit, to batch: WriteBatch, userId: String) -> Bool {
        let account = Self.hasFieldsBesidesMetadata(split.account)
        if account { batch.updateData(split.account, forDocument: db.collection("users").document(userId)) }
        if let record = split.record { batch.setData(record.fields, forDocument: db.document(record.path), merge: true) }
        return account || split.record != nil
    }
}
