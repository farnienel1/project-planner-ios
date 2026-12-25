//
//  Rulebook+SiteAuditEdit.swift
//  Project Planner
//
//  RULEBOOK 1.183.0 §29 (P701, P702, owner 25 Dec): who may hide a job's site audit from operatives, what a save writes in
//  "Visible to operatives", and who may change a saved audit. Typed wrappers for web `lib/canonical/siteAuditEdit.ts`.
//

import Foundation

extension CanonicalBusinessEngine {
    /// `canSetSiteAuditVisibility(user)`: admins, and everybody who is not an operative. `user`: `AppUser.permissionSubject`.
    nonisolated static func canSetSiteAuditVisibility(_ user: [String: Any]?) -> Bool {
        callJSON("canSetSiteAuditVisibility", arguments: [user ?? NSNull()]) as? Bool ?? false
    }

    /// `siteAuditVisibilityToSave({ user, chosen, stored })`. `stored` nil = a new audit. Nil when the script did not answer.
    nonisolated static func siteAuditVisibilityToSave(user: [String: Any]?, chosen: Bool, stored: Bool?) -> Bool? {
        let input: [String: Any] = ["user": user ?? NSNull(), "chosen": chosen, "stored": stored ?? NSNull()]
        return callJSON("siteAuditVisibilityToSave", arguments: [input]) as? Bool
    }

    /// `canEditSiteAudit(audit, { user, userId, earlierIds, organizationId, homeOrganizationId })`. `userId`: the signed-in
    /// account; `earlierIds`: the ids they had before; the open company and the one their account names.
    nonisolated static func canEditSiteAudit(
        createdByUserId: String?,
        user: [String: Any]?,
        userId: String?,
        earlierIds: [String],
        organizationId: String?,
        homeOrganizationId: String?
    ) -> Bool {
        let audit: [String: Any] = ["createdByUserId": createdByUserId ?? NSNull()]
        let viewer: [String: Any] = [
            "user": user ?? NSNull(),
            "userId": userId ?? NSNull(),
            "earlierIds": earlierIds,
            "organizationId": organizationId ?? NSNull(),
            "homeOrganizationId": homeOrganizationId ?? NSNull(),
        ]
        return callJSON("canEditSiteAudit", arguments: [audit, viewer]) as? Bool ?? false
    }
}

/// "Visible to operatives" of a job's site audit, as a save writes it.
@MainActor
enum SiteAuditVisibility {
    /// The signed-in person's own profile (`UserStore.refreshJobAccessViewer`), for an audit that waits to be sent. Nil
    /// while it is not known.
    static var signedInPerson: AppUser?

    /// The form's answer: `siteAuditVisibilityToSave`, except the one case of `keepsShowingAHiddenAudit`.
    static func toSave(user: AppUser?, chosen: Bool, stored: Bool?) -> Bool {
        if keepsShowingAHiddenAudit(user: user, stored: stored) { return true }
        return ruled(user: user, chosen: chosen, stored: stored)
    }

    /// Asked again of `maker` when the audit is sent. `chosen` is the form's answer: an audit saved as hidden is never
    /// shown by this, and the form's answer in the one case still stands.
    static func whenSent(maker: AppUser, chosen: Bool, stored: Bool?) -> Bool {
        if chosen, keepsShowingAHiddenAudit(user: maker, stored: stored) { return true }
        return ruled(user: maker, chosen: chosen, stored: stored)
    }

    private static func ruled(user: AppUser?, chosen: Bool, stored: Bool?) -> Bool {
        CanonicalBusinessEngine.siteAuditVisibilityToSave(user: user?.permissionSubject, chosen: chosen, stored: stored) ?? chosen
    }

    /// STILL WITH THE OWNER (P701): somebody at operative level changes their own audit that a manager has hidden. This app
    /// makes it visible again, as it always did; the rulebook keeps it hidden. Take this function out when the owner has
    /// chosen the rulebook's answer.
    private static func keepsShowingAHiddenAudit(user: AppUser?, stored: Bool?) -> Bool {
        stored == false && !CanonicalBusinessEngine.canSetSiteAuditVisibility(user?.permissionSubject)
    }

    /// Who is asked again when an audit that waited is sent: the person who made it, only while they are signed in with the
    /// audit's own company open. Nil otherwise: what was chosen is sent, and the server decides.
    static func makerToAskAgain(
        createdByUserId: String,
        organizationId: String,
        signedInUserId: String?,
        openOrganizationId: String?
    ) -> AppUser? {
        guard let signedInUserId, !signedInUserId.isEmpty, createdByUserId == signedInUserId,
              organizationIdsMatch(openOrganizationId, organizationId) else { return nil }
        return signedInPerson
    }
}
