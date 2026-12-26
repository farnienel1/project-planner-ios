import Foundation

/// RULEBOOK 1.60.1 §13: the timesheet notice ids of one signature. Each signature of a pay run — the person's
/// (`timesheet_pending_manager_signoff`) or the line manager's counter-signature (`timesheet_signed_by_manager`, and its
/// `line_manager_peer_update` rows) — gets its own row and push, keyed by the signature instant
/// (`timesheetNotificationDedupeKey` / `lineManagerPeerNoticeKey` `signedAtMs`). A retry of the same signature builds the
/// same ids. The instant is read from the signed draft here, so a call site cannot drop it.
enum TimesheetSignatureNotices {
    struct Signature: Equatable {
        /// REV N of the signed version (nil / 0 the original), RULEBOOK 1.55.0.
        let revision: Int?
        /// The signature instant: `operativeSignedAt` for the person, `managerSignedAt` for the counter-signature.
        let signedAt: Date?
    }

    /// The person's signature on `draft` (after `TimesheetDraftStore.applySignOff(role: "operative")`).
    static func ownerSigned(_ draft: TimesheetDraft) -> Signature {
        Signature(revision: draft.revision, signedAt: draft.operativeSignedAt)
    }

    /// The line manager's counter-signature on `draft` (after `applySignOff(role: "manager")`).
    static func counterSigned(_ draft: TimesheetDraft) -> Signature {
        Signature(revision: draft.revision, signedAt: draft.managerSignedAt)
    }

    /// The `timesheet_pending_manager_signoff` row id for one line manager. Nil when the script did not answer.
    static func pendingNoticeId(subjectId: String, managerId: String, weekStart: Date, signature: Signature) -> UUID? {
        CanonicalBusinessEngine.timesheetNotificationDedupeKey(
            type: AppNotification.NotificationType.timesheetPendingManagerSignoff.rawValue,
            subjectId: subjectId,
            periodStartDayKey: OrganizationRulebookContext.dayKey(weekStart),
            timeZone: OrganizationRulebookContext.timeZoneIdentifier,
            recipientId: managerId,
            revision: signature.revision,
            signedAt: signature.signedAt
        ).map(NotificationService.syntheticNotificationId(fromKey:))
    }

    /// RULEBOOK 1.181.0 (P671) `timesheetSignedNotices`: every row a counter-signature writes, the person's first, then their
    /// other line managers'. `signer` is the signed-in user as the recipient rules read them. Empty when the script did
    /// not answer.
    static func signedNotices(
        subject: AppUser,
        signer: Any,
        signedByName: String,
        weekStart: Date,
        weekEnd: Date,
        signature: Signature,
        changedByReviewer: Bool = false,
        payChanged: Bool = false,
        roster: [[String: Any]]
    ) -> [RulebookTimesheetSignedNotice] {
        // The recipient rules' person with the name fields the notices read.
        let person = RulebookPeople.person(subject).merging(subject.noticePerson) { _, name in name }
        return CanonicalBusinessEngine.timesheetSignedNotices([
            "subject": person,
            "signer": signer,
            "signedByName": signedByName,
            "periodStartDayKey": OrganizationRulebookContext.dayKey(weekStart),
            "periodEndDayKey": OrganizationRulebookContext.dayKey(weekEnd),
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
            "revision": signature.revision.map { $0 as Any } ?? NSNull(),
            "signedAtMs": signature.signedAt.map { ($0.timeIntervalSince1970 * 1000).rounded(.down) as Any } ?? NSNull(),
            "changedByReviewer": changedByReviewer,
            "payChanged": payChanged,
            "roster": roster,
        ])
    }

    /// RULEBOOK 1.190.0 §13 (owner 26 Dec) `timesheetDeclinedEntryNotices`: something declined was deleted and the same added
    /// again (those who sign the timesheet are told), or a self-signed person changed something declined (every admin is).
    /// `before`: the sheet as the person had it; `after`: the one they saved.
    static func declinedEntryNotices(
        subject: AppUser,
        before: TimesheetDraft,
        after: TimesheetDraft,
        weekStart: Date,
        currency: String?,
        roster: [[String: Any]]
    ) -> [RulebookTimesheetSignedNotice] {
        func sheet(_ draft: TimesheetDraft) -> [String: Any] {
            var map = FirebaseBackend.firestoreJSON(TimesheetDraftStore.asFirestoreMap(draft)) as? [String: Any] ?? [:]
            map["extraEntryReviews"] = TimesheetLateExtrasSupport.storedReviews(draft)
            return map
        }
        return CanonicalBusinessEngine.timesheetDeclinedEntryNotices([
            "subject": RulebookPeople.person(subject).merging(subject.noticePerson) { _, name in name },
            "before": sheet(before),
            "after": sheet(after),
            "periodStartDayKey": OrganizationRulebookContext.dayKey(weekStart),
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
            "revision": RulebookJSON.orNull(after.revision),
            "currency": RulebookJSON.orNull(currency),
            "roster": roster,
        ])
    }
}
