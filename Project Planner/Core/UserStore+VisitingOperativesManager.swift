//
//  UserStore+VisitingOperativesManager.swift
//  Project Planner
//
//  A manager with the Operatives permission whose own company is another one than the open one. The security rules refuse
//  them adding, switching off and deleting people, pay, the line manager, the allowance and the contact details
//  (`operativesManagerWritesAccepted`), and accept this company's name for an operative (`memberNames/{uid}`) and what is
//  on the operative's `operatives` row (owner 24 Nov: "any operative in that organisation"). Web:
//  `isVisitingOperativesManager`, `canEditNameAndQualifications`, `EditOperativeHere`.
//

import Foundation

extension CanonicalBusinessEngine {
    /// `operativesManagerWritesAccepted(user, { organizationId })`: whether the security rules take an Operatives manager's
    /// people writes in `organizationId`. `ownCompany` is the company their account names. True when the script did not
    /// answer: the rules then decide each save, as before.
    nonisolated static func operativesManagerWritesAccepted(
        manager: Bool, operatives: Bool, operativeMode: Bool, ownCompany: String?, organizationId: String?
    ) -> Bool {
        let user: [String: Any] = [
            "manager": manager, "operatives": operatives, "operativeMode": operativeMode,
            "organizationId": ownCompany ?? "", "homeOrganizationId": ownCompany ?? "",
        ]
        let options: [String: Any] = ["organizationId": organizationId ?? ""]
        return (callJSON("operativesManagerWritesAccepted", arguments: [user, options]) as? Bool) ?? true
    }
}

extension UserStore {
    /// Whether `person` is a manager with Operatives whose own company is another one than the open one, where the rules
    /// refuse their people writes. `ownCompany` is the company their account names (`sharedUserOrganizationId`): in a
    /// company they visit, `storedOrganizationId` of the signed-in profile is the open one.
    static func visitsAsOperativesManager(_ person: AppUser, ownCompany: String?, openCompany: String?) -> Bool {
        guard OtherCompanyPay.isVisitor(home: ownCompany, organizationId: openCompany),
              person.permissionLevel == .manager,
              CanonicalBusinessEngine.canManageOperatives(person.permissionSubject) else { return false }
        let flags = person.effectivePermissions
        return !CanonicalBusinessEngine.operativesManagerWritesAccepted(
            manager: flags.manager, operatives: flags.operatives, operativeMode: flags.operativeMode,
            ownCompany: ownCompany, organizationId: openCompany
        )
    }

    func visitsAsOperativesManager(_ person: AppUser) -> Bool {
        Self.visitsAsOperativesManager(
            person,
            ownCompany: firebaseBackend?.sharedUserOrganizationId,
            openCompany: firebaseBackend?.currentOrganization?.firestoreDocumentId
        )
    }

    /// The person at the screen is one. Never an admin, the creator, or a manager in their own company.
    var isVisitingOperativesManager: Bool {
        guard !hasAdminAccess(), let viewer = displayUser else { return false }
        return visitsAsOperativesManager(viewer)
    }

    /// The "+" that adds an operative (Operatives, Home).
    func canAddOperatives() -> Bool {
        canViewOperatives() && !isVisitingOperativesManager
    }

    /// May the person at the screen change only this person's name here and their qualifications? Never the Super Admin's.
    /// `opened` as in `canOpenEditProfile`.
    func canEditNameAndQualifications(_ target: AppUser, opened: AppUser? = nil) -> Bool {
        guard !hasAdminAccess(), let viewer = displayUser,
              !isProtectedSuperAdmin(target), !isProtectedSuperAdmin(opened ?? target) else { return false }
        return Self.canEditNameAndQualifications(
            target, viewer: viewer,
            ownCompany: firebaseBackend?.sharedUserOrganizationId,
            openCompany: firebaseBackend?.currentOrganization?.firestoreDocumentId
        )
    }

    /// Any operative of the open company, whatever their own one (`memberNameWriterManagesOperative`), but not an account of
    /// this company that also holds a manager or admin flag, which the rules refuse.
    static func canEditNameAndQualifications(
        _ target: AppUser, viewer: AppUser, ownCompany: String?, openCompany: String?
    ) -> Bool {
        guard visitsAsOperativesManager(viewer, ownCompany: ownCompany, openCompany: openCompany),
              CanonicalBusinessEngine.memberNameWriterManagesOperative(
                writer: viewer.permissionSubject, subject: target.permissionSubject
              ) else { return false }
        if OtherCompanyPay.isVisitor(target, organizationId: openCompany) { return true }
        let role = staffAccountRole(for: target)
        return !role.isManager && !role.isAdmin && !role.isSuperAdmin
    }
}
