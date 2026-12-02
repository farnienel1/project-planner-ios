//
//  Rulebook+BookablePeople.swift
//  Project Planner
//
//  Rulebook 1.102.0 (docs/RULEBOOK.md §11, owner decision 2 Dec, (a)): a person who has not finished sign-up is never
//  offered on a booking picker. Web `lib/canonical/userRosterSegment.ts`, called through `CanonicalBusinessEngine`;
//  nothing is decided in Swift:
//    - `personSignUpPending` — `passwordSet` exactly false, or `status` pending in any letter case; never a ghost.
//    - `isBookablePerson` — current (never an anonymised deleted profile), not inactive, and not pending.
//  Existing bookings of a pending person stay and are still shown; only new bookings are refused.
//  Every call fails open (the person stays bookable, as before 1.102.0) when the script does not answer.
//

import Foundation

extension CanonicalBusinessEngine {
    /// The users-document fields `personSignUpPending` / `isBookablePerson` read.
    nonisolated static func bookablePersonRow(
        email: String,
        firstName: String,
        surname: String,
        name: String,
        displayName: String,
        passwordSet: Bool,
        status: String?,
        ghost: Bool,
        isActive: Bool
    ) -> [String: Any] {
        [
            "email": email,
            "firstName": firstName,
            "surname": surname,
            "name": name,
            "displayName": displayName,
            "passwordSet": passwordSet,
            "status": status.map { $0 as Any } ?? NSNull(),
            "ghost": ghost,
            "isActive": isActive,
        ]
    }

    /// `isBookablePerson(person)`. Nil when the script did not answer.
    nonisolated static func isBookablePerson(row: [String: Any]) -> Bool? {
        callJSON("isBookablePerson", arguments: [row]) as? Bool
    }

    /// `personSignUpPending(person)`. Nil when the script did not answer.
    nonisolated static func personSignUpPending(row: [String: Any]) -> Bool? {
        callJSON("personSignUpPending", arguments: [row]) as? Bool
    }
}

/// App plumbing over the 1.102.0 rules for the Swift models. Not a rule.
enum BookablePeople {
    static func row(_ user: AppUser) -> [String: Any] {
        CanonicalBusinessEngine.bookablePersonRow(
            email: user.email,
            firstName: user.firstName,
            surname: user.surname,
            name: user.documentName,
            displayName: user.documentDisplayName,
            passwordSet: user.passwordSet,
            status: user.status,
            ghost: user.isGhost,
            isActive: user.isActive
        )
    }

    /// Whether the profile may be offered on a booking picker. Fails open (true) when the script does not answer.
    static func isBookable(_ user: AppUser) -> Bool {
        CanonicalBusinessEngine.isBookablePerson(row: row(user)) ?? true
    }

    /// Whether the profile has not finished sign-up. Fails open (false) when the script does not answer.
    static func signUpPending(_ user: AppUser) -> Bool {
        CanonicalBusinessEngine.personSignUpPending(row: row(user)) ?? false
    }

    /// Emails (lower case, trimmed) of pending users documents that no signed-up users document shares: an Operatives
    /// row on one of these emails would book the pending person under the row (web `buildSchedulablePeople`).
    static func pendingOnlyEmails(_ users: [AppUser]) -> Set<String> {
        var accepted = Set<String>()
        var pending = Set<String>()
        for user in users {
            let email = emailKey(user.email)
            guard !email.isEmpty else { continue }
            if signUpPending(user) { pending.insert(email) } else { accepted.insert(email) }
        }
        return pending.subtracting(accepted)
    }

    /// The `users` account a rulebook row names (web `bookLabourUserForRowAsStored`): for each id in order (the row's
    /// `userId`, then its `personKey`), the account with that id, else the account that lists it as a same-email id,
    /// else the account that lists it as a former id (`formerUserIds`, an invite id they accepted). Ids compare without
    /// case. Nil when none does.
    static func accountForRow(_ users: [AppUser], ids: [String]) -> AppUser? {
        for raw in ids {
            let id = idKey(raw)
            guard !id.isEmpty else { continue }
            if let direct = users.first(where: { idKey($0.id) == id }) { return direct }
            if let aliased = users.first(where: { user in user.sameEmailUserIds.contains { idKey($0) == id } }) { return aliased }
            if let former = users.first(where: { user in user.formerUserIds.contains { idKey($0) == id } }) { return former }
        }
        return nil
    }

    /// Web `preferBookableAccount` (review of #486, N3): when the account found is a kept pending invite placeholder —
    /// never a deactivated account — the person's live signed-up account on the same email, or the one listing it in
    /// `formerUserIds`, speaks for them. Otherwise the same account (the caller skips it when it is not bookable).
    static func preferBookableAccount(_ users: [AppUser], _ user: AppUser?) -> AppUser? {
        guard let user, !isBookable(user), signUpPending(user) else { return user }
        let email = emailKey(user.email)
        let userKey = idKey(user.id)
        if !email.isEmpty,
           let live = users.first(where: { $0.id != user.id && emailKey($0.email) == email && isBookable($0) }) {
            return live
        }
        if let live = users.first(where: { other in
            other.id != user.id && isBookable(other) && other.formerUserIds.contains { idKey($0) == userKey }
        }) {
            return live
        }
        return user
    }

    static func emailKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func idKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}
