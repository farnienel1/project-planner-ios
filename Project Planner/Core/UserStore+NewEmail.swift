//
//  UserStore+NewEmail.swift
//  Project Planner
//
//  RULEBOOK 1.186.0 §11: Edit user refuses an email a colleague in the same company has (`newEmailRefusal`), and a saved
//  name, email or mobile goes only onto what is this person's: a colleague who shares the address keeps their own account,
//  Managers entry and email claim (`personIdentityWrites`, 1.188.0 also when who has the address could not be read).
//

import Foundation
import FirebaseFirestore

/// Which documents besides the person's own take a saved name, email and mobile, as `personIdentityWrites` answers it.
struct IdentityFollowers: Equatable {
    var accountIds: Set<String> = []
    var managerRowIds: Set<String> = []
    /// The company's claim on the asked address is theirs or nobody's, so it goes when they leave the address.
    var claimIsTheirs = false
}

extension UserStore {
    /// How long a check of an address may take before it counts as not read.
    static let emailCheckSeconds: Double = 15

    /// `PersonIdentity`.
    static func identity(firstName: String, surname: String, email: String) -> [String: Any] {
        ["firstName": firstName, "surname": surname, "email": email]
    }

    /// `person` of `newEmailRefusal` and `personIdentityWrites`, with the name on their account under the company's own.
    static func identityPerson(_ user: AppUser) -> [String: Any] {
        let account = MemberNameOverlay.accountName(user)
        return [
            "id": user.id,
            "formerUserIds": user.formerUserIds,
            "ghost": user.isGhost,
            "accountName": ["firstName": account.firstName, "surname": account.surname],
        ]
    }

    /// `otherAccountsOnEmail`: the accounts on `email` besides the person's own. One under an old id of theirs is in it, as
    /// on the website: `newEmailRefusal` and `personIdentityWrites` tell it apart themselves.
    static func othersOnEmail(_ found: CompanyAccountsOnEmail, email: String, personId: String) -> [[String: Any]] {
        CanonicalBusinessEngine.callJSON(
            "otherAccountsOnEmail", arguments: [["person": ["id": personId], "email": email, "accounts": found.accounts]]
        ) as? [[String: Any]] ?? []
    }

    /// Who in the open company has `email`. Nil when it could not be read in time.
    func accountsOnEmail(_ email: String, person: AppUser, everybody: Bool) async -> CompanyAccountsOnEmail? {
        guard let firebaseBackend, let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId, !orgId.isEmpty else { return nil }
        let reads = CompanyAccountsReads.server(firebaseBackend.db)
        let personId = person.id
        do {
            return try await BoundedWait.run(seconds: Self.emailCheckSeconds) {
                try await CompanyAccountsReader.read(
                    organizationId: orgId, email: email, everybody: everybody, personId: personId, reads: reads
                )
            }
        } catch {
            print("🔥🔥🔥 DEBUG: accounts on the email not read: \(error.localizedDescription)")
            return nil
        }
    }

    /// `newEmailRefusal` for a save of this person: the words, or nil when the email may be saved or did not change. Asked
    /// before the first write (Edit user) and before a person's own new sign-in address is sent its confirmation.
    func newEmailRefusal(for user: AppUser, firstName: String, surname: String, email: String) async -> String? {
        let stored = StaffEmailIdentity.emailKey(user.email)
        guard StaffEmailIdentity.emailKey(email) != stored else { return nil }
        let found = await accountsOnEmail(email, person: user, everybody: true)
        return Self.newEmailRefusal(for: user, firstName: firstName, surname: surname, email: email, found: found)
    }

    static func newEmailRefusal(
        for user: AppUser,
        firstName: String,
        surname: String,
        email: String,
        found: CompanyAccountsOnEmail?
    ) -> String? {
        CanonicalBusinessEngine.newEmailRefusal(
            person: identityPerson(user),
            before: identity(firstName: user.firstName, surname: user.surname, email: user.email),
            next: identity(firstName: firstName, surname: surname, email: email),
            sameEmailAccounts: found.map { othersOnEmail($0, email: email, personId: user.id) } ?? [],
            emailClaimUserId: found?.emailClaimUserId,
            emailUnread: found == nil
        )
    }

    /// What takes a saved name, email and mobile besides the person's own document, on the address they had and on the one
    /// they get. Who else has an address is read only when something on it could be a colleague's.
    func identityFollowers(
        of before: AppUser,
        firstName: String,
        surname: String,
        savedEmail: String,
        organizationId: String
    ) async -> IdentityFollowers {
        guard let firebaseBackend else { return IdentityFollowers() }
        let had = StaffEmailIdentity.emailKey(before.email)
        let gets = StaffEmailIdentity.emailKey(savedEmail)
        let addresses = Set([had, gets]).filter { !$0.isEmpty }
        var out = IdentityFollowers()
        for address in addresses.sorted() {
            let leaves = address == had && had != gets
            let listed = StaffEmailIdentity.userIds(sharing: address, in: organizationUsers).subtracting([before.id])
            let rowsHere = await firebaseBackend.managerRows(organizationId: organizationId, emails: [address])
            guard leaves || !listed.isEmpty || !rowsHere.isEmpty else { continue }
            let theirs = Self.identityFollowers(
                of: before, firstName: firstName, surname: surname, address: address, managerRows: rowsHere,
                found: await accountsOnEmail(address, person: before, everybody: false),
                actorUserId: currentUser?.id ?? ""
            )
            out.accountIds.formUnion(theirs.accountIds)
            out.managerRowIds.formUnion(theirs.managerRowIds)
            if address == had { out.claimIsTheirs = theirs.claimIsTheirs }
        }
        return out
    }

    /// What is this person's on `address`: which accounts and Managers rows take the change. `before` is the person as they
    /// were, `managerRows` the company's Managers rows as stored, `found` who has the address (nil: not read, then only rows
    /// with an id or the full name of this person).
    static func identityFollowers(
        of before: AppUser,
        firstName: String,
        surname: String,
        address: String,
        managerRows: [(id: String, data: [String: Any])],
        found: CompanyAccountsOnEmail?,
        actorUserId: String,
        now: Date = Date()
    ) -> IdentityFollowers {
        let organizationId = OrganizationRulebookContext.organizationId ?? before.organizationId
        var input: [String: Any] = [
            "organizationId": organizationId,
            "person": identityPerson(before),
            // Whether this save may be made at all was asked before; here only whose each document is.
            "homeOrganizationId": organizationId,
            "opened": identity(firstName: before.firstName, surname: before.surname, email: address),
            "next": identity(firstName: firstName, surname: surname, email: address),
            "writer": ["userId": actorUserId, "isAdmin": true, "platform": "ios"],
            "sameEmailAccounts": found.map { othersOnEmail($0, email: address, personId: before.id) } ?? [],
            "staffRows": managerRows.map { row -> [String: Any] in
                var out = CompanyAccountsReader.storedName(row.data)
                out["collection"] = "managers"
                out["id"] = row.id
                for field in ["email", "linkedUserId", "userId", "uid"] {
                    if let text = row.data[field] as? String { out[field] = text }
                }
                return out
            },
            "emailUnread": found == nil,
            "nowMs": now.timeIntervalSince1970 * 1000,
        ]
        if let found { input["emailClaimUserId"] = found.emailClaimUserId ?? NSNull() }
        var out = IdentityFollowers()
        if let found {
            // The iPhone frees the address somebody had (P776), but only when the company's claim on it is theirs.
            out.claimIsTheirs = CanonicalBusinessEngine.callJSON("emailClaimGoesWithPerson", arguments: [[
                "person": ["id": before.id, "formerUserIds": before.formerUserIds],
                "claimUserId": found.emailClaimUserId ?? NSNull(),
            ] as [String: Any]]) as? Bool ?? false
        }
        guard let plan = CanonicalBusinessEngine.callJSON("personIdentityWrites", arguments: [input]) as? [String: Any],
              let writes = plan["writes"] as? [[String: Any]] else { return out }
        for path in writes.compactMap({ $0["path"] as? String }) {
            let parts = path.split(separator: "/").map(String.init)
            if parts.count == 2, parts[0] == "users" { out.accountIds.insert(parts[1]) }
            if parts.count == 4, parts[2] == "managers" { out.managerRowIds.insert(parts[3]) }
        }
        return out
    }
}
