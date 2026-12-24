import Foundation

// RULEBOOK 1.157.0 §13 "Reminders a phone sets on itself" (web `lib/canonical/localReminders.ts`): when a deadline's two
// notices fire and in what words. Every day and clock time is the organisation's, never the phone's.

/// One notice of a deadline (`deadlineReminderNotices`): the reminder before it, or the one on the due morning.
nonisolated struct RulebookDeadlineNotice: Equatable, Sendable {
    /// False for `deadline_reminder`, true for `deadline_due`.
    let isDue: Bool
    let title: String
    let message: String
    /// 08:00 organisation time; also the inbox row's `createdAt`.
    let fireAt: Date
}

extension CanonicalBusinessEngine {
    /// `deadlineReminderNotices({ deadline, jobName, timeZone })`: `reminderDaysBefore` days before the due day (none when
    /// it is not set) and on the due morning. None for a completed deadline, one with no due date, or no answer.
    nonisolated static func deadlineReminderNotices(
        title: String,
        location: String?,
        status: String,
        due: Date?,
        reminderDaysBefore: Int?,
        jobName: String,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> [RulebookDeadlineNotice] {
        var deadline: [String: Any] = ["title": title, "status": status]
        if let location { deadline["location"] = location }
        if let due { deadline["dueMs"] = (due.timeIntervalSince1970 * 1000).rounded() }
        if let reminderDaysBefore { deadline["reminderDaysBefore"] = reminderDaysBefore }
        let input: [String: Any] = ["deadline": deadline, "jobName": jobName, "timeZone": timeZone]
        let rows = callJSON("deadlineReminderNotices", arguments: [input]) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let type = row["type"] as? String, let title = row["title"] as? String,
                  let message = row["message"] as? String, let fireAtMs = (row["fireAtMs"] as? NSNumber)?.doubleValue else { return nil }
            return RulebookDeadlineNotice(
                isDue: type == "deadline_due", title: title, message: message, fireAt: Date(timeIntervalSince1970: fireAtMs / 1000)
            )
        }
    }
}
