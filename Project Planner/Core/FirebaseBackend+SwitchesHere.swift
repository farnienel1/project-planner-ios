//
//  FirebaseBackend+SwitchesHere.swift
//  Project Planner
//
//  RULEBOOK 1.195.0 §11: the switches an admin changes on Edit user of somebody whose own company is another one go on
//  their membership of the open company (`orgMembershipWriteFields`), never on their account (web `membershipToggles`).
//

import Foundation
import FirebaseFirestore

extension OrgMembershipSwitches {
    /// Whether a role, on a membership or on the company's own list, says a level.
    static func saysALevel(_ role: Any?) -> Bool {
        let text = (role as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !text.isEmpty && text != "member"
    }

    /// `next` of `orgMembershipWriteFields`: the `changed` switches as `shown`. A membership with no switch at all gives
    /// the ones of their level only while it has none, so it gets every one as the screen shows them; one whose role says
    /// no level gets `levelHere` with it, and only the change where nobody says their level (nil). None is made whole.
    static func next(
        stored: [String: Any]?,
        changed: [String],
        shown: UserPermissions,
        level: RulebookPermissionLevel,
        levelHere: RulebookPermissionLevel?,
        isActive: Bool
    ) -> [String: Any] {
        func switches(_ keys: [String]) -> [String: Bool] {
            Dictionary(uniqueKeysWithValues: keys.compactMap { key in shown.flag(key).map { (key, $0) } })
        }
        guard let stored else {
            return ["role": level.rawValue, "accountActive": isActive, "permissions": switches(UserPermissions.rulebookFields)]
        }
        let says = saysALevel(stored["role"])
        let whole = held(stored).isEmpty && (says || levelHere != nil)
        var next: [String: Any] = ["permissions": switches(whole ? UserPermissions.rulebookFields : changed)]
        if !says, let levelHere { next["role"] = levelHere.rawValue }
        return next
    }
}

/// Their membership, or the company's own list, could not be read, or says another level than the page shows.
nonisolated struct SwitchesHereUnreadError: LocalizedError {
    var errorDescription: String? { CanonicalBusinessEngine.companyDetailsUnreadMessage }
}

extension FirebaseBackend {
    /// Saves the `changed` switches of `person` on their membership here, read from the server first: with no answer, or
    /// when they have another level here than the one they are shown at, nothing is saved.
    func saveSwitchesHere(of person: AppUser, changed: [String], shown: UserPermissions) async throws {
        guard !changed.isEmpty else { return }
        let organizationId = normalizedOrganizationId(currentOrganization?.firestoreDocumentId ?? "")
        let ref = db.collection("users").document(person.id).collection("orgMemberships").document(organizationId)
        guard !organizationId.isEmpty,
              let snapshot = try? await Self.readDocumentFromServer(ref, timeoutSeconds: 8) else { throw SwitchesHereUnreadError() }
        let stored = snapshot.data()
        var levelHere: RulebookPermissionLevel?
        if let stored, !OrgMembershipSwitches.saysALevel(stored["role"]) {
            guard let list = await companyMemberListNow(organizationId: organizationId) else { throw SwitchesHereUnreadError() }
            if OrgMembershipSwitches.saysALevel(list.members[person.id]) {
                levelHere = person.asOpenCompanyHasThem(
                    organizationId: organizationId,
                    homeOrganizationId: person.storedOrganizationId,
                    membership: stored,
                    membersRole: list.members[person.id],
                    creatorUserId: list.creatorUserId
                ).permissionLevel
                if levelHere != person.permissionLevel { throw SwitchesHereUnreadError() }
            }
        }
        _ = try await writeOrgMembership(
            userId: person.id,
            organizationId: organizationId,
            next: OrgMembershipSwitches.next(
                stored: stored, changed: changed, shown: shown, level: person.permissionLevel, levelHere: levelHere,
                isActive: person.isActive
            ),
            writer: "admin",
            createIfMissing: true
        )
    }
}
