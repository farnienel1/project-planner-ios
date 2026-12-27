//
//  Rulebook+LinkedRosterRow.swift
//  Project Planner
//
//  Rulebook 1.113.0–1.113.3 (docs/RULEBOOK.md §11, §16; owner decision 7 Dec: "its on their card as well as in their
//  profile"). Web `lib/canonical/linkedRosterRow.ts`, called through `CanonicalBusinessEngine`; nothing is decided here:
//    - `linkedRosterRowFor` — the person's own `operatives` row, or null (then nothing is written; a row is never
//      created, never another account's, never for a Deleted profile).
//    - `linkedRosterRowProfileFields` — `{ set, remove }` for that stored row (names, phone, trade; staff also email,
//      active flag and pay; `self` only `LINKED_ROW_SELF_FIELDS`).
//    - `personPhone` — the profile's `mobileNumber` first, else the row's `phone`.
//  The copy goes profile → row only, never back.
//

import Foundation

/// Who saved the profile: the person themselves (My Profile) or staff (Edit User).
nonisolated enum RulebookLinkedRosterRowActor: String, Sendable {
    case selfSave = "self"
    case staff
}

/// What `linkedRosterRowFor` answered.
nonisolated enum RulebookLinkedRosterRowAnswer: Equatable, Sendable {
    /// The person's own row (its document id).
    case row(String)
    /// No row is theirs: write nothing.
    case none
    /// The script did not answer: write nothing.
    case unavailable
}

/// `linkedRosterRowProfileFields` → the changed keys to set and the keys to delete.
nonisolated struct RulebookLinkedRosterRowWrite: @unchecked Sendable {
    var set: [String: Any]
    var remove: [String]
    var isEmpty: Bool { self.set.isEmpty && self.remove.isEmpty }
}

/// The open company's own Operatives and Managers entries, users documents and email claims, read together (web
/// `holdStaffHere`): `ownStaffRows` asks all three whose an entry is.
nonisolated struct CompanyStaffHere {
    /// `{ collection, id, data }`.
    var rows: [[String: Any]] = []
    /// `{ id, data }`.
    var users: [[String: Any]] = []
    /// Email (lower case) → users id; nil when the claims could not be read.
    var emailClaims: [String: String]?

    /// A stored document without its lists and maps: they say nothing about whose it is.
    static func identity(_ data: [String: Any]) -> [String: Any] {
        FirebaseBackend.firestoreJSON(data.filter { !($0.value is [Any]) && !($0.value is [String: Any]) }) as? [String: Any] ?? [:]
    }

    func input(organizationId: String, user: [String: Any]) -> [String: Any] {
        [
            "organizationId": organizationId, "user": user, "rows": rows, "users": users,
            "emailClaims": emailClaims.map { $0 as Any } ?? NSNull(),
        ]
    }
}

/// `staffRowsActiveWrites`: the entries to turn off or on, and the note on the membership here.
nonisolated struct StaffRowsActiveWrites: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        var collection: String
        var id: String
        var isActive: Bool
    }
    var entries: [Entry]
    var membershipSet: [String: [String]]
    var membershipRemove: [String]
}

/// The Firestore reads and the write the profile → row copy needs (`UserStore.linkedRowCopy`); tests pass fakes.
struct LinkedRowCopyIO {
    /// `organizations/{orgId}/userEmails/{email}.userId` per email; nil when none could be read.
    var emailClaims: (_ organizationId: String, _ emails: [String]) async -> [String: String]?
    /// The stored row (JSON values), or nil when it is gone.
    var storedRow: (_ organizationId: String, _ rowId: String) async throws -> [String: Any]?
    var write: (_ organizationId: String, _ rowId: String, _ write: RulebookLinkedRosterRowWrite) async throws -> Void
    /// The emails this company's own claims give a person; none when they could not be read. Asked only for a save by staff
    /// of somebody whose own company is another one.
    var emailsGivenHere: (_ organizationId: String, _ userId: String) async -> [String] = { _, _ in [] }
}

/// What the profile → row copy did.
nonisolated enum LinkedRowCopyResult: Equatable, Sendable {
    /// Not in operative mode: no row is kept in step (web guard).
    case notOperative
    /// `linkedRosterRowFor` answered null: no row is theirs.
    case noRow
    /// The row it named is gone: never created again.
    case rowGone(String)
    /// The row already matches the profile.
    case nothingToWrite(String)
    case written(String)
    /// The packed script did not answer (`linkedRosterRowFor` or `linkedRosterRowProfileFields`).
    case rulebookUnavailable
    /// A read or the write failed.
    case failed(String)

    /// The text shown instead of "saved" (`profileSaveStepFailedText`): My Profile (`selfSave`) or Edit User (`staff`,
    /// which names the person). Nil when nothing went wrong.
    func message(actor: RulebookLinkedRosterRowActor, name: String? = nil) -> String? {
        switch self {
        case .rulebookUnavailable:
            return CanonicalBusinessEngine.operativesRecordFailedText(
                actor: actor, name: name, reason: "the rules could not be read on this phone."
            )
        case .failed(let reason):
            return CanonicalBusinessEngine.operativesRecordFailedText(actor: actor, name: name, reason: reason)
        default:
            return nil
        }
    }

    /// My Profile's own text.
    var errorMessage: String? { message(actor: .selfSave) }
}

extension CanonicalBusinessEngine {
    /// `profileSaveStepFailedText({ step: 'operativesRecord', actor, name, reason })` (1.159.0): the profile was saved,
    /// but the copy onto the person's own Operatives row failed.
    nonisolated static func operativesRecordFailedText(actor: RulebookLinkedRosterRowActor, name: String?, reason: String) -> String {
        let input: [String: Any] = ["step": "operativesRecord", "actor": actor.rawValue, "name": name ?? "", "reason": reason]
        return callJSON("profileSaveStepFailedText", arguments: [input]) as? String
            ?? "Saved. Updating the Operatives record failed: \(reason)"
    }

    /// `LINKED_ROW_SELF_FIELDS`. Nil when the script did not load.
    nonisolated static var linkedRowSelfFields: [String]? {
        constant("LINKED_ROW_SELF_FIELDS", as: [String].self)
    }

    /// `linkedRosterRowFor({ organizationId, user: { id, data }, rows, users, emailClaims, actor, signedInEmail,
    /// previousEmail })`. `rows` and `users` are `{ id, data }` documents of this organisation; `emailClaims` is
    /// `email → userId` from `organizations/{orgId}/userEmails` (nil when none could be read: the rulebook then reads
    /// the claim from the users documents).
    nonisolated static func linkedRosterRowFor(
        organizationId: String,
        user: [String: Any],
        rows: [[String: Any]],
        users: [[String: Any]],
        emailClaims: [String: String]?,
        actor: RulebookLinkedRosterRowActor,
        signedInEmail: String?,
        previousEmail: String?
    ) -> RulebookLinkedRosterRowAnswer {
        let input: [String: Any] = [
            "organizationId": organizationId,
            "user": user,
            "rows": rows,
            "users": users,
            "emailClaims": emailClaims.map { $0 as Any } ?? NSNull(),
            "actor": actor.rawValue,
            "signedInEmail": signedInEmail.map { $0 as Any } ?? NSNull(),
            "previousEmail": previousEmail.map { $0 as Any } ?? NSNull(),
        ]
        guard let answer = callJSON("linkedRosterRowFor", input: input, mapKeys: ["emailClaims"]) else { return .unavailable }
        if answer is NSNull { return .none }
        guard let row = answer as? [String: Any], let id = row["id"] as? String, !id.isEmpty else { return .unavailable }
        return .row(id)
    }

    /// `linkedRosterRowProfileFields({ user, row, actor, privatePay, kind, organizationId, homeOrganizationId, activeHere,
    /// previousMobile })` for the stored `row`. With the open company and the one the account names, somebody of another
    /// company keeps the pay and the active flag of their row here, but for `activeHere`: the status this save gave them.
    /// Since 1.195.0 their row keeps its phone too when the profile has none, unless it is `previousMobile`: the number the
    /// profile had before this save. Nil when the script did not answer. A `null` in `set` (none expected) is returned as
    /// `NSNull`; the writer deletes it.
    nonisolated static func linkedRosterRowProfileFields(
        user: [String: Any],
        row: [String: Any],
        actor: RulebookLinkedRosterRowActor,
        privatePay: Bool,
        kind: String = "operatives",
        organizationId: String? = nil,
        homeOrganizationId: String? = nil,
        activeHere: Bool? = nil,
        previousMobile: String? = nil
    ) -> RulebookLinkedRosterRowWrite? {
        let input: [String: Any] = [
            "user": user,
            "row": row,
            "actor": actor.rawValue,
            "privatePay": privatePay,
            "kind": kind,
            "organizationId": organizationId.map { $0 as Any } ?? NSNull(),
            "homeOrganizationId": homeOrganizationId.map { $0 as Any } ?? NSNull(),
            "activeHere": activeHere.map { $0 as Any } ?? NSNull(),
            "previousMobile": previousMobile.map { $0 as Any } ?? NSNull(),
        ]
        guard let answer = callJSONUncached("linkedRosterRowProfileFields", arguments: [input]) as? [String: Any] else {
            return nil
        }
        return RulebookLinkedRosterRowWrite(
            set: answer["set"] as? [String: Any] ?? [:],
            remove: (answer["remove"] as? [Any])?.compactMap { $0 as? String } ?? []
        )
    }

    /// `ownStaffRows({ organizationId, user, rows, users, emailClaims })` (1.191.0 §11): the open company's own Operatives and
    /// Managers entries that are `user`'s, as `{ collection, id, data }`. None when the script did not answer.
    nonisolated static func ownStaffRows(organizationId: String, user: [String: Any], staff: CompanyStaffHere) -> [[String: Any]] {
        guard !staff.rows.isEmpty else { return [] }
        return callJSONUncached("ownStaffRows", arguments: [staff.input(organizationId: organizationId, user: user)]) as? [[String: Any]] ?? []
    }

    /// `staffRowsActiveWrites({ organizationId, homeOrganizationId, user, rows, users, emailClaims, membership, isActive, level })`
    /// (1.191.0 §11): what Deactivate or Reactivate here writes on this company's own entries for somebody whose own company is
    /// another one, and on their membership here the note of which entries it turned off. Nil when the script did not answer.
    nonisolated static func staffRowsActiveWrites(
        organizationId: String,
        homeOrganizationId: String,
        user: [String: Any],
        staff: CompanyStaffHere,
        membership: [String: Any],
        isActive: Bool,
        level: String
    ) -> StaffRowsActiveWrites? {
        var input = staff.input(organizationId: organizationId, user: user)
        input["homeOrganizationId"] = homeOrganizationId
        input["membership"] = FirebaseBackend.firestoreJSON(membership)
        input["isActive"] = isActive
        input["level"] = level
        guard let answer = callJSONUncached("staffRowsActiveWrites", arguments: [input]) as? [String: Any],
              let rows = answer["entries"] as? [[String: Any]],
              let note = answer["membership"] as? [String: Any] else { return nil }
        return StaffRowsActiveWrites(
            entries: rows.compactMap { row in
                guard let collection = row["collection"] as? String, let id = row["id"] as? String,
                      let isActive = row["isActive"] as? Bool else { return nil }
                return .init(collection: collection, id: id, isActive: isActive)
            },
            membershipSet: note["set"] as? [String: [String]] ?? [:],
            membershipRemove: note["remove"] as? [String] ?? []
        )
    }

    /// `personPhone({ user, row })`: the phone to show and search for a person. Nil when the script did not answer.
    nonisolated static func personPhone(user: [String: Any]?, row: [String: Any]?) -> String? {
        let input: [String: Any] = [
            "user": user.map { $0 as Any } ?? NSNull(),
            "row": row.map { $0 as Any } ?? NSNull(),
        ]
        return callJSONUncached("personPhone", arguments: [input]) as? String
    }
}

extension CanonicalBusinessEngine {
    /// `preferredOperativeRow(a, b)` (1.161.0 §11) over every row of one person: the active row, then the most
    /// qualifications, then the newest, then the lowest id. The first row when the script did not answer.
    @MainActor static func preferredOperativeRow(_ rows: [Operative]) -> Operative? {
        func input(_ operative: Operative) -> [String: Any] {
            var row = operative.rulebookQualificationOperativeRow
            row["updatedAt"] = epochMilliseconds(operative.updatedAt)
            return row
        }
        guard var preferred = rows.first else { return nil }
        for row in rows.dropFirst() {
            let answer = callJSON("preferredOperativeRow", arguments: [input(preferred), input(row)]) as? [String: Any]
            if let id = answer?["id"] as? String, id != preferred.documentId, id == row.documentId { preferred = row }
        }
        return preferred
    }
}

/// The inputs the 1.113 linked-row rules read, built from what this phone holds. App plumbing, not a rule.
enum LinkedRosterRowContext {
    /// A users document as `linkedRosterRowFor` / `linkedRosterRowProfileFields` read it: the `BookingPersonIdContext`
    /// document (stored `organizationId`, email, ghost, names, active flag) plus phone, trade and stored pay.
    static func profileDocument(_ user: AppUser) -> [String: Any] {
        var document = BookingPersonIdContext.userDocument(user)
        var data = document["data"] as? [String: Any] ?? [:]
        data["mobileNumber"] = user.mobileNumber.map { $0 as Any } ?? NSNull()
        data["tradeTypePreset"] = user.tradeTypePreset.map { $0 as Any } ?? NSNull()
        data["tradeTypeCustom"] = user.tradeTypeCustom.map { $0 as Any } ?? NSNull()
        data["payBasis"] = user.payBasis.map { $0 as Any } ?? NSNull()
        data["dayRate"] = user.dayRate.map { $0 as Any } ?? NSNull()
        data["hourlyRate"] = user.hourlyRate.map { $0 as Any } ?? NSNull()
        document["data"] = data
        return document
    }

    /// Whether this save took the profile's number (`previousMobile`) off.
    static func tookOffTheirNumber(_ saved: AppUser, previousMobile: String?) -> Bool {
        func text(_ value: String?) -> String { (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        return text(saved.mobileNumber).isEmpty && !text(previousMobile).isEmpty
    }

    /// The signed-in person in the open company (web `organizationSessionUser`: `organizationId` is the open one), for their
    /// own row there. Without their account's names, trade and pay: what a company says of a person is its own (1.195.0 §11).
    static func signedInHere(_ user: AppUser, organizationId: String) -> [String: Any] {
        ["id": user.id, "data": [
            "organizationId": organizationId, "email": user.email, "ghost": user.isGhost,
            "passwordSet": user.passwordSet, "isActive": user.isActive,
        ] as [String: Any]]
    }

    /// The `operatives` rows as `{ id, data }`: `{ id, email, linkedUserId, isActive }` and, since RULEBOOK 1.161.0,
    /// what `linkedRosterRowFor` picks between several matching rows by (qualifications, expiry dates, certificates,
    /// `updatedAt`), so a save reaches the same row as on web.
    static func rowDocuments(_ operatives: [Operative]) -> [[String: Any]] {
        operatives.compactMap { operative -> [String: Any]? in
            var row = operative.catalogueOperativeRow
            row.merge(operative.rulebookQualificationOperativeRow) { current, _ in current }
            row["updatedAt"] = CanonicalBusinessEngine.epochMilliseconds(operative.updatedAt)
            return BookingPersonIdContext.operativeDocument(row)
        }
    }

    /// The emails on the rows (`rowDocuments`) that are linked to this account.
    static func emailsOnLinkedRows(_ rows: [[String: Any]], userId: String) -> [String] {
        rows.compactMap { row in
            guard let data = row["data"] as? [String: Any], let linked = data["linkedUserId"] as? String,
                  linked.caseInsensitiveCompare(userId) == .orderedSame else { return nil }
            return data["email"] as? String
        }
    }

    /// The emails whose `userEmails` claims a save can match a row on (web `linkedRowEmailClaims`): the signed-in
    /// email (self), the person's email and their previous email; trimmed, lower case, no blanks, no repeats.
    static func claimEmails(_ emails: [String?]) -> [String] {
        var seen = Set<String>()
        return emails.compactMap { raw -> String? in
            let email = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !email.isEmpty, seen.insert(email).inserted else { return nil }
            return email
        }
    }
}
