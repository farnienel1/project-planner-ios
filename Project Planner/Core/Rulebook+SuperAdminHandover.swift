//
//  Rulebook+SuperAdminHandover.swift
//  Project Planner
//
//  Owner list point 180: a Super Admin who deletes their own account chooses the next one on that screen, as on the website
//  (`HandoverSuperAdminDialog`): an active admin (`superAdminSuccessors`), or an active member who is made an admin first.
//

import Foundation

/// Who was picked, and whether they are made an administrator first.
struct SuperAdminHandoverPick {
    let person: AppUser
    let makeAdmin: Bool
}

@MainActor
enum SuperAdminHandover {
    /// "Or make a member an admin and the super admin": the active people (`rosterSegment`) who are not in `admins`, never
    /// the signed-in person (`ownIds`) and never somebody whose own company is another one (`ownCompanyIsAnother`), by name.
    static func members(_ roster: [AppUser], admins: [AppUser], ownIds: Set<String>, organizationId: String?) -> [AppUser] {
        let left = ownIds.union(admins.map(\.id))
        return roster
            .filter { $0.isStoredUserDocument && !left.contains($0.id) }
            .filter { CanonicalBusinessEngine.rosterSegment($0) == "active" }
            .filter {
                !CanonicalBusinessEngine.ownCompanyIsAnother(
                    organizationId: organizationId, homeOrganizationId: $0.storedOrganizationId ?? $0.organizationId
                )
            }
            .sorted {
                let order = name($0).compare(name($1), options: [.caseInsensitive, .diacriticInsensitive])
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
    }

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
}
