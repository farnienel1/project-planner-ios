//
//  Rulebook+OrgRoster.swift
//  Project Planner
//
//  Rulebook 1.11.0 (docs/RULEBOOK.md §1, §11, §14): who is on an organisation's roster and at what level. Web
//  `lib/canonical/orgRoster.ts` (`organizationLevelFor`, `rosterMembersForOrganization`), called through
//  `CanonicalBusinessEngine`. A person whose `users/{uid}.organizationId` names another company keeps their level in
//  this organisation from their membership, else the `members` role — never another company's flags; the creator is
//  always this organisation's super admin. Nothing is decided here.
//

import Foundation

/// `OrgRosterLevel`.
nonisolated struct RulebookOrgRosterLevel: Equatable, Sendable {
    var level: RulebookPermissionLevel
    var isSuperAdmin: Bool
    /// `users` | `membership` | `members` | `creator`.
    var source: String
}

extension CanonicalBusinessEngine {
    /// `organizationLevelFor({ organizationId, userId, user, membership, membersRole, creatorUserId })`. Nil when the
    /// script did not answer.
    nonisolated static func organizationLevelFor(
        organizationId: String,
        userId: String,
        user: [String: Any]?,
        membership: [String: Any]?,
        membersRole: String?,
        creatorUserId: String?
    ) -> RulebookOrgRosterLevel? {
        var input: [String: Any] = ["organizationId": organizationId, "userId": userId]
        if let user { input["user"] = user }
        if let membership { input["membership"] = membership }
        if let membersRole { input["membersRole"] = membersRole }
        if let creatorUserId { input["creatorUserId"] = creatorUserId }
        guard let row = callJSON("organizationLevelFor", arguments: [input]) as? [String: Any],
              let level = (row["level"] as? String).flatMap(RulebookPermissionLevel.init(rawValue:)) else { return nil }
        return RulebookOrgRosterLevel(level: level, isSuperAdmin: row["isSuperAdmin"] as? Bool ?? false, source: row["source"] as? String ?? "users")
    }

    /// `isActiveHere({ organizationId, person, membership, staffRows })` (1.191.0 §11): whether a person is active in the open
    /// company. Somebody whose own company is another one: `accountActive` of their membership here (`organizationMemberActive`),
    /// and without it this company's own Operatives and Managers entries for them (`ownStaffRows`); never their account.
    /// Everybody else: `isActive` as given. Nil when the script did not answer.
    nonisolated static func isActiveHere(
        organizationId: String,
        person: (id: String, homeOrganizationId: String?, isActive: Bool),
        membership: [String: Any]?,
        staffRows: [[String: Any]]
    ) -> Bool? {
        var input: [String: Any] = [
            "organizationId": organizationId,
            "person": ["id": person.id, "organizationId": person.homeOrganizationId ?? "", "isActive": person.isActive] as [String: Any],
            "staffRows": staffRows,
        ]
        if let membership { input["membership"] = FirebaseBackend.firestoreJSON(membership) }
        return callJSON("isActiveHere", arguments: [input]) as? Bool
    }

    /// `rosterMembersForOrganization(...)` → `anchoredIds` and `unreadIds` (the people this device must keep on the
    /// roster even when their document could not be read). Nil when the script did not answer.
    nonisolated static func rosterAnchors(
        organizationId: String,
        userDocuments: [[String: Any]],
        members: [String: Any],
        creatorUserId: String?,
        signedInUserId: String?,
        missingIds: [String]
    ) -> (anchoredIds: [String], unreadIds: [String])? {
        var input: [String: Any] = [
            "organizationId": organizationId,
            "users": userDocuments,
            "members": members,
            "missingIds": missingIds,
        ]
        if let creatorUserId { input["creatorUserId"] = creatorUserId }
        if let signedInUserId { input["signedInUserId"] = signedInUserId }
        guard let row = callJSON("rosterMembersForOrganization", arguments: [input]) as? [String: Any] else { return nil }
        return (row["anchoredIds"] as? [String] ?? [], row["unreadIds"] as? [String] ?? [])
    }
}

extension AppUser {
    /// 1.130.0 §14, 1.191.0 §11 (points 89 and 90): the signed-in person in a company that is not their own is Super Admin only
    /// as its creator (`isOrganizationSuperAdmin`), and an admin there otherwise, also while it is not known who made it. Neither
    /// the mark on their account nor one on their membership counts there. In their own company nothing changes.
    func withSuperAdminOfOpenCompany(organizationId: String, homeOrganizationId: String?, creatorUserId: String?) -> AppUser {
        guard CanonicalBusinessEngine.ownCompanyIsAnother(organizationId: organizationId, homeOrganizationId: homeOrganizationId),
              let made = CanonicalBusinessEngine.isOrganizationSuperAdmin(
                  viewerId: id, viewerIsSuperAdmin: false, viewerOrganizationId: homeOrganizationId,
                  organizationId: organizationId,
                  creatorUserId: creatorUserId?.trimmingCharacters(in: .whitespacesAndNewlines)
              ) else { return self }
        var user = self
        user.isSuperAdmin = made && (role == .admin || permissions.adminAccess)
        return user
    }

    /// Somebody whose own company is another one, as the open company has them on every list (web `withLevelHere`): the
    /// level and the switches of their membership here (`users/{uid}/orgMemberships/{orgId}`), as their own session and
    /// Edit user on the website read it. A switch it does not hold, and every one where the membership was not read, is
    /// the standard of the level on this company's own list (`effectivePermissions`). None is ever the one of their other
    /// company; the two self-manage switches are `organizationSelfManageFlags`. Active or inactive is `isActiveHere`, asked of
    /// the same membership and, where it was not read, of `staffRows`: this company's own entries for them. Everybody else is
    /// returned as they are.
    func asOpenCompanyHasThem(
        organizationId: String,
        homeOrganizationId: String?,
        membership: [String: Any]?,
        membersRole: String?,
        creatorUserId: String?,
        staffRows: [[String: Any]] = []
    ) -> AppUser {
        guard let homeOrganizationId,
              CanonicalBusinessEngine.ownCompanyIsAnother(organizationId: organizationId, homeOrganizationId: homeOrganizationId) else { return self }
        let account: [String: Any] = ["organizationId": homeOrganizationId]
        var user = self
        user.isActive = CanonicalBusinessEngine.isActiveHere(
            organizationId: organizationId,
            person: (id: id, homeOrganizationId: homeOrganizationId, isActive: isActive),
            membership: membership,
            staffRows: staffRows
        ) ?? isActive
        let isListed = membersRole != nil || (creatorUserId ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == id
        if membership != nil || isListed,
           let level = CanonicalBusinessEngine.organizationLevelFor(
               organizationId: organizationId,
               userId: id,
               user: account,
               membership: membership.flatMap {
                   FirebaseBackend.firestoreJSON(OrgMembershipSwitches.sayingItsLevel($0, listedRole: membersRole)) as? [String: Any]
               },
               membersRole: membersRole,
               creatorUserId: creatorUserId
           ),
           level.source != "users" {
            let held = OrgMembershipSwitches.held(membership)
            let standard = CanonicalBusinessEngine.effectivePermissions(
                ["role": level.level.rawValue, "isSuperAdmin": level.isSuperAdmin], level: level.level
            ) ?? [:]
            user.permissions = UserPermissions().applying(standard).applying(held)
            user = user.atOrganizationLevel(level)
            // What the account stores says their level in the other company.
            user.operativeModeStored = held["operativeMode"] ?? (level.level == .operative)
            user.storedLevelFlags = nil
            user.storedRoleText = nil
        }
        return user.applyingOrganizationSelfManageFlags(
            organizationId: organizationId, userDocument: account, membership: membership, creatorUserId: creatorUserId
        )
    }

    /// The signed-in person as read from their membership in a company that is not their own (`loadDeviceSessionProfile`): one
    /// that names no level has the level of this company's own list, as its list of people shows them (`sayingItsLevel`). Where
    /// the list names none either they stay as read, with no level at all.
    func atListedLevel(membership: [String: Any], listedRole: String) -> AppUser {
        // A Super Admin mark on a membership says nothing here (§14).
        let unmarked = membership.filter { $0.key != "isSuperAdmin" }
        guard let role = OrgMembershipSwitches.sayingItsLevel(unmarked, listedRole: listedRole)["role"] as? String,
              role != membership["role"] as? String,
              let level = CanonicalBusinessEngine.organizationLevelFor(
                  organizationId: "-", userId: id, user: nil, membership: nil, membersRole: role, creatorUserId: nil
              ), level.level.rawValue == role.lowercased() else { return self }
        return atOrganizationLevel(level)
    }

    /// This person shown at `level` in the open organisation (`organizationLevelFor`). Only the in-memory roster row
    /// changes; their users document (another company's) is never rewritten from it.
    func atOrganizationLevel(_ level: RulebookOrgRosterLevel) -> AppUser {
        var user = self
        switch level.level {
        case .admin:
            user.role = .admin
            user.permissions.adminAccess = true
            user.permissions.operativeMode = false
        case .manager:
            user.role = .manager
            user.permissions.adminAccess = false
            user.permissions.manager = true
            user.permissions.operativeMode = false
        case .operative:
            user.role = .operative
            user.permissions.adminAccess = false
            user.permissions.manager = false
            user.permissions.operativeMode = true
        }
        user.isSuperAdmin = level.isSuperAdmin
        return user
    }
}

/// Why Deactivate or Reactivate of somebody whose own company is another one changed nothing.
nonisolated enum StatusHereError: LocalizedError, Equatable {
    case unread
    case noMembership

    var errorDescription: String? {
        switch self {
        case .unread: return CanonicalBusinessEngine.companyDetailsUnreadMessage
        case .noMembership: return "This company has no record of their access, so nothing was changed."
        }
    }
}

/// The switches a membership (`users/{uid}/orgMemberships/{orgId}`) holds, as it is stored.
nonisolated enum OrgMembershipSwitches {
    /// Each switch it holds, in its map or beside it (web `membershipTogglesHeld`). One it does not hold is left out.
    static func held(_ membership: [String: Any]?) -> [String: Bool] {
        guard let membership else { return [:] }
        let nested = membership["permissions"] as? [String: Any] ?? [:]
        let keys = CanonicalBusinessEngine.constant("ORG_MEMBERSHIP_PERMISSION_KEYS", as: [String].self) ?? UserPermissions.rulebookFields
        var out: [String: Bool] = [:]
        for key in keys {
            if let value = (nested[key] as? Bool) ?? (membership[key] as? Bool) { out[key] = value }
        }
        return out
    }

    /// `person` as the user type rules read them, with the switches of their membership here in place of their account's.
    /// One the membership does not hold is no longer there.
    static func subject(_ person: [String: Any], holding held: [String: Bool]) -> [String: Any] {
        var out = person
        for key in UserPermissions.rulebookFields { out[key] = nil }
        for (key, value) in held { out[key] = value }
        out["permissions"] = held
        return out
    }

    /// Of a planned change of user type only the level and the switches the sheet showed go on their membership here; every
    /// other switch it holds stays as it is.
    static func writingOnly(shown: [String: Bool]?, _ writes: [RulebookAccountTypeWrite]) -> [RulebookAccountTypeWrite] {
        let written = Set((shown ?? [:]).keys).union(["adminAccess", "manager", "operativeMode"])
        return writes.map { write in
            guard case .membership(let path, let role, let permissions) = write else { return write }
            return .membership(path: path, role: role, permissions: permissions.filter { written.contains($0.key) })
        }
    }

    /// A membership with no role, whose switches say no level either, has the level of this company's own list, as web
    /// `membershipLevel`; an admin on the list is one there whatever the switches say.
    static func sayingItsLevel(_ membership: [String: Any], listedRole: String?) -> [String: Any] {
        let role = (membership["role"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard role.isEmpty || role.lowercased() == "member", let listedRole else { return membership }
        let switches = held(membership)
        let listedAdmin = CanonicalBusinessEngine.organizationLevelFor(
            organizationId: "-", userId: "-", user: nil, membership: nil, membersRole: listedRole, creatorUserId: nil
        )?.level == .admin
        let saysAdmin = switches["adminAccess"] == true || membership["isSuperAdmin"] as? Bool == true
        if saysAdmin || (!listedAdmin && (switches["operativeMode"] == true || switches["manager"] == true)) { return membership }
        var out = membership
        out["role"] = listedRole
        return out
    }
}

extension CanonicalBusinessEngine {
    /// `COMPANY_DETAILS_UNREAD_MESSAGE`.
    nonisolated static var companyDetailsUnreadMessage: String {
        constant("COMPANY_DETAILS_UNREAD_MESSAGE", as: String.self)
            ?? "This company's details could not be read, so nothing was changed. Try again."
    }
}
