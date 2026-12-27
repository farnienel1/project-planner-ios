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

    /// The form's answer: `siteAuditVisibilityToSave`. An operative changing their own audit that a manager has hidden
    /// keeps it hidden (owner 26 Dec, point 70).
    static func toSave(user: AppUser?, chosen: Bool, stored: Bool?) -> Bool {
        ruled(user: user, chosen: chosen, stored: stored)
    }

    /// Asked again of `maker` when the audit is sent. `chosen` is the form's answer: an audit saved as hidden is never
    /// shown by this.
    static func whenSent(maker: AppUser, chosen: Bool, stored: Bool?) -> Bool {
        ruled(user: maker, chosen: chosen, stored: stored)
    }

    private static func ruled(user: AppUser?, chosen: Bool, stored: Bool?) -> Bool {
        CanonicalBusinessEngine.siteAuditVisibilityToSave(user: user?.permissionSubject, chosen: chosen, stored: stored) ?? chosen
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

extension SiteAudit {
    /// Rulebook §29 `siteAuditsVisibleToViewer(audits, { operativeMode, viewerIds })`: an operative sees the audits marked
    /// visible to operatives and the ones written under any of `viewerIds`; everyone else sees every audit. When the script
    /// did not answer an operative sees only those marked visible.
    static func visibleToViewer(_ audits: [SiteAudit], operativeMode: Bool, viewerIds: [String]) -> [SiteAudit] {
        let rows: [[String: Any]] = audits.enumerated().map { index, audit in
            ["index": index, "visibleToOperatives": audit.visibleToOperatives, "createdByUserId": audit.createdByUserId]
        }
        let viewer: [String: Any] = ["operativeMode": operativeMode, "viewerIds": viewerIds]
        guard let shown = CanonicalBusinessEngine.callJSON("siteAuditsVisibleToViewer", arguments: [rows, viewer]) as? [[String: Any]] else {
            return operativeMode ? audits.filter(\.visibleToOperatives) : audits
        }
        return shown.compactMap { ($0["index"] as? NSNumber)?.intValue }
            .filter { audits.indices.contains($0) }
            .map { audits[$0] }
    }

    /// Rulebook §29 `siteAuditListOrder(audits, timeZone)` (owner, 26 Dec): the newest audit date first, by its day in the
    /// company's time zone; on the same day the one made last first. When the script did not answer: the one made last first.
    static func inListOrder(
        _ audits: [SiteAudit],
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> [SiteAudit] {
        func ms(_ date: Date) -> Double { (date.timeIntervalSince1970 * 1000).rounded() }
        let rows: [[String: Any]] = audits.enumerated().map { index, audit in
            [
                "index": index,
                "id": WorkDocumentKeys.storedId(for: audit.id),
                "dateMs": ms(audit.date),
                "createdAtMs": ms(audit.createdAt),
            ]
        }
        let answer = CanonicalBusinessEngine.callJSON("siteAuditListOrder", arguments: [rows, timeZone]) as? [[String: Any]] ?? []
        let ordered = answer.compactMap { ($0["index"] as? NSNumber)?.intValue }
            .filter { audits.indices.contains($0) }
            .map { audits[$0] }
        return ordered.count == audits.count ? ordered : audits.sorted { $0.createdAt > $1.createdAt }
    }
}
