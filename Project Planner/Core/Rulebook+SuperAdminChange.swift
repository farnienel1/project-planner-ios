//
//  Rulebook+SuperAdminChange.swift
//  Project Planner
//
//  RULEBOOK 1.188.0 §11 (points 129 and 130) and 1.187.0 (point 156): who Super Admin may be passed on to, and the words
//  around it: web `lib/canonical/superAdminChange.ts` through `CanonicalBusinessEngine.callJSON`.
//

import Foundation

extension CanonicalBusinessEngine {
    /// `superAdminSuccessors(roster, currentUserId, { organizationId })`: the people who may become Super Admin, by name.
    /// Never a ghost, nor somebody whose own company is another one. Empty when the script did not answer.
    @MainActor static func superAdminSuccessors(_ roster: [AppUser], currentUserId: String, organizationId: String?) -> [AppUser] {
        superAdminList("superAdminSuccessors", roster, currentUserId: currentUserId, organizationId: organizationId)
    }

    /// `superAdminPromotable(roster, currentUserId, { organizationId })` (1.196.0): the active people who can be made an
    /// administrator and the Super Admin in one step, by name; nobody `superAdminSuccessors` lists.
    @MainActor static func superAdminPromotable(_ roster: [AppUser], currentUserId: String, organizationId: String?) -> [AppUser] {
        superAdminList("superAdminPromotable", roster, currentUserId: currentUserId, organizationId: organizationId)
    }

    @MainActor private static func superAdminList(
        _ function: String, _ roster: [AppUser], currentUserId: String, organizationId: String?
    ) -> [AppUser] {
        let stored = roster.filter(\.isStoredUserDocument)
        let rows = stored.map { user -> [String: Any] in
            let row: [String: Any] = [
                "id": user.id, "firstName": user.firstName, "surname": user.surname, "email": user.email,
                "name": user.documentName, "displayName": user.documentDisplayName,
                "role": user.role.rawValue, "isActive": user.isActive, "passwordSet": user.passwordSet,
                "permissions": user.permissions.rulebookMap, "ghost": user.isGhost,
            ]
            return row.merging(superAdminCompany(user)) { current, _ in current }
        }
        let options: [String: Any] = ["organizationId": organizationId ?? ""]
        let answer = callJSON(function, arguments: [rows, currentUserId, options]) as? [[String: Any]] ?? []
        let byId = Dictionary(stored.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return answer.compactMap { row in (row["id"] as? String).flatMap { byId[$0] } }
    }

    /// What `superAdminSuccessors`, `superAdminPromotable` and `superAdminTransferWrites` read of somebody's own company:
    /// the one their account names, and since 1.197.0 `accountNamesNoCompany`, only when the account was read and names none
    /// (an older script does not look at it).
    static func superAdminCompany(_ user: AppUser) -> [String: Any] {
        var row: [String: Any] = ["homeOrganizationId": user.storedOrganizationId ?? ""]
        if user.accountNamesNoCompany, user.storedOrganizationId == nil { row["accountNamesNoCompany"] = true }
        return row
    }

    /// `canChangeSuperAdmin(viewer, target, { creatorUserId, organizationId })`: whether Change Super Admin is offered on this
    /// profile: the signed-in person's own, when they are the Super Admin here. The company's creator is, also with no
    /// `isSuperAdmin` stored (point 74). The stored flag when the script did not answer.
    @MainActor static func canChangeSuperAdmin(
        viewer: AppUser, target: AppUser, creatorUserId: String?, organizationId: String?
    ) -> Bool {
        func row(_ user: AppUser) -> [String: Any] {
            var row = RulebookPeople.person(user)
            row["organizationId"] = user.storedOrganizationId ?? user.organizationId
            return row
        }
        let options: [String: Any] = ["creatorUserId": creatorUserId ?? "", "organizationId": organizationId ?? ""]
        return callJSON("canChangeSuperAdmin", arguments: [row(viewer), row(target), options]) as? Bool
            ?? (viewer.isSuperAdmin && viewer.id == target.id)
    }

    /// `superAdminChangeQuestion(person).message`: what is asked before it is passed on, because it cannot be undone.
    @MainActor static func superAdminChangeMessage(_ person: AppUser?) -> String {
        let answer = callJSON("superAdminChangeQuestion", arguments: [superAdminNamed(person)]) as? [String: Any]
        return answer?["message"] as? String
            ?? "This administrator will become the Super Admin. You will stay an administrator. Other permission toggles stay as they are."
    }

    /// `superAdminChangedText(person)`: after it was passed on.
    @MainActor static func superAdminChangedText(_ person: AppUser) -> String {
        callJSON("superAdminChangedText", arguments: [superAdminNamed(person)]) as? String ?? "Ownership transferred."
    }

    /// `SUPER_ADMIN_CHANGE_SUBTITLE` and `SUPER_ADMIN_SUCCESSOR_EMPTY`.
    nonisolated static let superAdminChangeSubtitle: String =
        constant("SUPER_ADMIN_CHANGE_SUBTITLE", as: String.self) ?? "Pick another administrator to take over."
    nonisolated static let superAdminSuccessorEmpty: String =
        constant("SUPER_ADMIN_SUCCESSOR_EMPTY", as: String.self) ?? "You need another administrator first."

    @MainActor private static func superAdminNamed(_ person: AppUser?) -> Any {
        guard let person else { return NSNull() }
        return ["firstName": person.firstName, "surname": person.surname, "email": person.email]
    }
}
