//
//  OperativeProfileLinkPolicy.swift
//  Project Planner
//
//  When this phone may create an `operatives` row for an app account (qualifications need one), and which existing
//  row is that person's. Found while tracing "Unknown person" booking ids in Data health: rows were created with a
//  random id whenever the phone's list (possibly only a cache copy) had no row on the email, and an operative's own
//  phone re-linked another row's email by a name match. Neither may happen again:
//  - which row is theirs is RULEBOOK 1.184.0 §11 `qualificationRowPlan` (P674): the row on their email, under one of
//    their logins or linked to one; never by name, and never a colleague's row on a shared email;
//  - a row is created only once the `operatives` list has had a server snapshot, so "no row" is a fact;
//  - an operative-level account never creates or re-links a row (only staff do, through Manage Users).
//

import Foundation

@MainActor
enum OperativeProfileLinkPolicy {
    enum Decision: Equatable {
        /// The person's existing row.
        case existing(UUID)
        /// No row is this person's, the list is the server's, and the actor may create one.
        case create
        /// The `operatives` list has not come from the server yet: no row is created from a cache copy.
        case refuseListNotLoaded
        /// The actor is operative level (or unknown): only staff create or link rows.
        case refuseNotStaff
        /// No email and no id to match on, or the rulebook did not answer: nothing is guessed.
        case refuseCannotMatch
    }

    static let listNotLoadedMessage = "The people list is still loading. Try again in a moment."
    static let notStaffMessage = "Your account is not linked to an operative profile yet. Ask an admin to link it in Manage Users."
    static let cannotMatchMessage = "Could not check this person's operative profile. Check their email and try again."

    static func message(for decision: Decision) -> String? {
        switch decision {
        case .existing, .create: return nil
        case .refuseListNotLoaded: return listNotLoadedMessage
        case .refuseNotStaff: return notStaffMessage
        case .refuseCannotMatch: return cannotMatchMessage
        }
    }

    /// `qualificationRowPlan` for `subject`: the id of their own row, and whether one would be made for them. `users` is
    /// every account of the company (`UserStore.unfoldedOrganizationUsers`). `emailClaims` (1.199.0,
    /// `RulebookRosterSnapshot.emailClaimsHere`): the row on an email this company gave them is theirs too; an older script
    /// ignores it. Nil when the script did not answer.
    static func plan(
        for subject: AppUser,
        actorLevel: RulebookPermissionLevel?,
        operatives: [Operative],
        users: [AppUser],
        emailClaims: [String: String]? = nil,
        listConfirmedByServer: Bool
    ) -> (decision: String, rowId: String?)? {
        let input: [String: Any] = [
            "person": account(subject),
            "viewerLevel": actorLevel.map { $0.rawValue as Any } ?? NSNull(),
            "operatives": operatives.map { row in
                row.catalogueOperativeRow
                    .merging(row.rulebookQualificationOperativeRow) { current, _ in current }
                    .merging([
                        "firstName": row.firstName,
                        "lastName": row.lastName,
                        "updatedAt": CanonicalBusinessEngine.epochMilliseconds(row.updatedAt),
                    ]) { current, _ in current }
            },
            "users": users.map(account),
            "emailClaims": emailClaims.map { $0 as Any } ?? NSNull(),
            "listLoaded": listConfirmedByServer,
        ]
        guard let answer = CanonicalBusinessEngine.callJSON("qualificationRowPlan", arguments: [input]) as? [String: Any],
              let decision = answer["decision"] as? String else { return nil }
        return (decision, answer["rowId"] as? String)
    }

    private static func account(_ user: AppUser) -> [String: Any] {
        [
            "id": user.id,
            "email": user.email,
            "firstName": user.firstName,
            "surname": user.surname,
            "formerUserIds": user.formerUserIds,
            "isActive": user.isActive,
            "passwordSet": user.passwordSet,
        ]
    }

    /// The row in `operatives` that is `subject`'s own (`qualificationRowPlan`), or nil. For an operative's own page, so
    /// without the email claims: the database takes their own save only on a row with the email they sign in with.
    static func existingRow(for subject: AppUser, in operatives: [Operative], users: [AppUser]) -> Operative? {
        guard let plan = Self.plan(for: subject, actorLevel: nil, operatives: operatives, users: users, listConfirmedByServer: true) else { return nil }
        return Self.row(of: plan, in: operatives)
    }

    private static func row(of plan: (decision: String, rowId: String?), in operatives: [Operative]) -> Operative? {
        guard plan.decision == "existing", let rowId = plan.rowId else { return nil }
        return operatives.first { $0.documentId.caseInsensitiveCompare(rowId) == .orderedSame }
    }

    /// What to do for `subject` when `actor` needs their `operatives` row.
    /// `actorLevel`: the actor's `permissionLevelOf` (nil when unknown). `listConfirmedByServer`:
    /// `OperativeStore.operativesConfirmedByServer`.
    static func decide(
        subject: AppUser,
        actorLevel: RulebookPermissionLevel?,
        operatives: [Operative],
        users: [AppUser],
        emailClaims: [String: String]? = nil,
        listConfirmedByServer: Bool
    ) -> Decision {
        let plan = Self.plan(
            for: subject, actorLevel: actorLevel, operatives: operatives, users: users, emailClaims: emailClaims,
            listConfirmedByServer: listConfirmedByServer
        )
        if let plan, let row = Self.row(of: plan, in: operatives) { return .existing(row.id) }
        guard let actorLevel, actorLevel != .operative else { return .refuseNotStaff }
        guard listConfirmedByServer else { return .refuseListNotLoaded }
        // `none`: no email to match on, or the only entry on it is a colleague's, which a second one would hide. The
        // rulebook's own text for the colleague is with the owner, so the message is the one this phone had.
        guard plan?.decision == "create" else { return .refuseCannotMatch }
        // RULEBOOK 1.34.0 §11: a ghost is a users document only; it never gets an `operatives` row.
        guard !subject.isGhost else { return .refuseCannotMatch }
        return .create
    }
}
