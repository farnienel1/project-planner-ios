//
//  Rulebook+SuperAdminHandover.swift
//  Project Planner
//
//  Owner list point 180: a Super Admin who deletes their own account chooses the next one on that screen, as on the website
//  (`HandoverSuperAdminDialog`): an active admin (`superAdminSuccessors`), or an active member who is made an admin first
//  (`superAdminPromotable`). The same people and rows for Change Super Admin on Edit user (point 129).
//

import Foundation

/// Who was picked, and whether they are made an administrator first.
struct SuperAdminHandoverPick {
    let person: AppUser
    let makeAdmin: Bool
}

@MainActor
enum SuperAdminHandover {
    /// `superAdminChangeQuestion(person, { makeAdmin }).message`.
    static func question(_ pick: SuperAdminHandoverPick) -> String {
        let person: [String: Any] = [
            "firstName": pick.person.firstName, "surname": pick.person.surname, "email": pick.person.email,
        ]
        let answer = CanonicalBusinessEngine.callJSON(
            "superAdminChangeQuestion", arguments: [person, ["makeAdmin": pick.makeAdmin]]
        ) as? [String: Any]
        return answer?["message"] as? String ?? CanonicalBusinessEngine.superAdminChangeMessage(pick.person)
    }

    static func name(_ person: AppUser) -> String {
        let name = person.fullName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? person.email : name
    }

    typealias Rule = @MainActor (_ roster: [AppUser], _ currentUserId: String, _ organizationId: String?) -> [AppUser]

    /// Every account of the company, not one for each email. The people as they are `listed` come first: of two accounts on
    /// one email the first of this company decides (RULEBOOK 1.197.0), so an older copy is never offered in its place, and a
    /// second account is offered when the listed one names no company.
    static func accounts(listed: [AppUser], all: [AppUser]) -> [AppUser] {
        let ids = Set(listed.map { $0.id.lowercased() })
        return listed + all.filter { !ids.contains($0.id.lowercased()) }
    }

    /// The answer of `superAdminSuccessors` or `superAdminPromotable`, without the signed-in person's own other accounts.
    static func offered(_ rule: Rule, accounts: [AppUser], me: AppUser, organizationId: String?) -> [AppUser] {
        let own = Set(RulebookPeople.ownerIds(for: me, users: accounts).map { $0.lowercased() })
        return rule(accounts, me.id, organizationId).filter { !own.contains($0.id.lowercased()) }
    }

    /// The roster of `superAdminTransferWrites`: every account with the company it names, and the signed-in person when the
    /// company's list does not hold them, so the account of somebody of another company is left alone (1.191.0). `ownCompany`
    /// is the company their account names: their profile here can be this company's membership, which does not say it.
    static func transferRoster(_ accounts: [AppUser], me: AppUser?, ownCompany: String?) -> [[String: Any]] {
        var people = accounts
        if var me, !people.contains(where: { $0.id.lowercased() == me.id.lowercased() }) {
            if let ownCompany, !ownCompany.isEmpty { me.storedOrganizationId = ownCompany }
            people.append(me)
        }
        return people.map { user in
            UserStore.unfoldedRosterRow(user).merging(CanonicalBusinessEngine.superAdminCompany(user)) { _, company in company }
        }
    }
}

extension UserStore {
    /// The people who may take over Super Admin (`superAdminSuccessors`).
    var superAdminSuccessors: [AppUser] {
        superAdminOffered { CanonicalBusinessEngine.superAdminSuccessors($0, currentUserId: $1, organizationId: $2) }
    }

    /// The members who can be made an administrator and the Super Admin in one step (`superAdminPromotable`).
    var superAdminPromotable: [AppUser] {
        superAdminOffered { CanonicalBusinessEngine.superAdminPromotable($0, currentUserId: $1, organizationId: $2) }
    }

    /// `SuperAdminHandover.accounts` of the open company, without anybody just deleted on this phone.
    var superAdminAccounts: [AppUser] {
        let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId ?? ""
        let all = unfoldedOrganizationUsers.filter { !RosterRetention.isTombstoned($0.id, organizationId: organizationId) }
        return SuperAdminHandover.accounts(listed: organizationUsers, all: MemberNameOverlay.apply(all, names: memberNames) ?? all)
    }

    var superAdminTransferRoster: [[String: Any]] {
        SuperAdminHandover.transferRoster(
            unfoldedOrganizationUsers, me: currentUser, ownCompany: firebaseBackend?.sharedUserOrganizationId
        )
    }

    private func superAdminOffered(_ rule: SuperAdminHandover.Rule) -> [AppUser] {
        guard let me = currentUser else { return [] }
        return SuperAdminHandover.offered(
            rule, accounts: superAdminAccounts, me: me, organizationId: firebaseBackend?.currentOrganization?.firestoreDocumentId
        )
    }
}
