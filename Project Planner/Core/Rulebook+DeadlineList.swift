import Foundation

// RULEBOOK 1.163.0–1.164.0 §23 "A job's deadline list": `deadlineList(input)`. Display only: nothing here is stored.
// `DLStore` narrows the deadlines (tab, search, Filter sheet) and gives them to the rule, which puts them in sections
// and in order: by due day in the company's time zone, two on the same day A to Z by title, none due last.

/// One section of `deadlineList`. Row ids are the deadlines' stored ids.
nonisolated struct RulebookDeadlineSection: Hashable, Sendable {
    /// `overdue`, `thisWeek`, … when grouped by due date, else the section's title.
    var id: String
    var title: String
    /// The Completed section on All, by due date: it has a Hide / Show button and opens shown (owner 24 Dec).
    var canCollapse: Bool
    var rowIds: [String]
}

/// One row of `deadlineList`'s six-week timeline.
nonisolated struct RulebookDeadlineTimelineRow: Hashable, Sendable {
    /// The deadline's stored id.
    var id: String
    /// Beside the title: "2 days overdue", "Met on time", else the due day ("Fri 27 Nov").
    var whenText: String
    /// Where the bar starts and how long it is, in days from the left edge; nil when none of it is in the six weeks.
    var barFrom: Double?
    var barDays: Double?
}

nonisolated struct RulebookDeadlineTimeline: Hashable, Sendable {
    var days: Int
    /// The day at the left edge.
    var startDayKey: String
    /// The middle of today, in days from the left edge.
    var todayAt: Double
    var rows: [RulebookDeadlineTimelineRow]
}

/// The parts of a `deadlineList` answer the Deadlines screen draws.
nonisolated struct RulebookDeadlineList: Hashable, Sendable {
    /// `deadlineSummaryLine` over every deadline given, in the list's order.
    var summary: String
    var sections: [RulebookDeadlineSection]
    /// Of the deadlines given that have a due date.
    var timeline: RulebookDeadlineTimeline
}

extension CanonicalBusinessEngine {
    /// `items` as `parseDeadlineItem` gives them (`DLDeadline.listItem`), in any order. `tab`, `grouping` and `sort` are
    /// keys of `DEADLINE_TABS`, `DEADLINE_GROUPINGS` and `DEADLINE_SORTS`. Nil when the script did not answer.
    nonisolated static func deadlineList(
        items: [[String: Any]],
        tab: String,
        grouping: String,
        sort: String,
        now: Date = Date(),
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> RulebookDeadlineList? {
        let input: [String: Any] = [
            "items": items,
            "tab": tab,
            "grouping": grouping,
            "sort": sort,
            "nowMs": (now.timeIntervalSince1970 * 1000).rounded(),
            "timeZone": timeZone,
        ]
        guard let answer = callJSON("deadlineList", arguments: [input]) as? [String: Any],
              let groups = answer["groups"] as? [[String: Any]],
              let timeline = answer["timeline"] as? [String: Any],
              let timelineRows = timeline["rows"] as? [[String: Any]] else { return nil }
        return RulebookDeadlineList(
            summary: answer["summary"] as? String ?? "",
            sections: groups.compactMap { group -> RulebookDeadlineSection? in
                guard let id = group["id"] as? String, let rows = group["rows"] as? [[String: Any]] else { return nil }
                return RulebookDeadlineSection(
                    id: id,
                    title: group["title"] as? String ?? id,
                    canCollapse: (group["canCollapse"] as? NSNumber)?.boolValue ?? false,
                    rowIds: rows.compactMap { $0["id"] as? String }
                )
            },
            timeline: RulebookDeadlineTimeline(
                days: (timeline["days"] as? NSNumber)?.intValue ?? 42,
                startDayKey: timeline["startDayKey"] as? String ?? "",
                todayAt: (timeline["todayAt"] as? NSNumber)?.doubleValue ?? 7.5,
                rows: timelineRows.compactMap { row -> RulebookDeadlineTimelineRow? in
                    guard let id = row["id"] as? String else { return nil }
                    let bar = row["bar"] as? [String: Any]
                    return RulebookDeadlineTimelineRow(
                        id: id,
                        whenText: row["whenText"] as? String ?? "",
                        barFrom: (bar?["from"] as? NSNumber)?.doubleValue,
                        barDays: (bar?["days"] as? NSNumber)?.doubleValue
                    )
                }
            )
        )
    }
}

/// One row of `deadlinePeopleForJob`: somebody a deadline may be given to.
nonisolated struct RulebookDeadlinePerson: Hashable, Sendable {
    var id: String
    var name: String
    /// "On this job", "On this job · Electrician"; anybody else their trade, or "Operative" / "Staff".
    var subtitle: String
    /// Booked on the job or on one of its tasks.
    var isLive: Bool
}

extension CanonicalBusinessEngine {
    /// RULEBOOK 1.181.0 `deadlinePeopleForJob(input)` (`WorkAccess.deadlinePeopleInput`), in the order to show them. Nil when
    /// the script did not answer.
    nonisolated static func deadlinePeopleForJob(_ input: [String: Any]) -> [RulebookDeadlinePerson]? {
        guard let rows = callJSON("deadlinePeopleForJob", arguments: [input]) as? [[String: Any]] else { return nil }
        return rows.compactMap { row in
            guard let id = row["id"] as? String else { return nil }
            return RulebookDeadlinePerson(
                id: id,
                name: row["name"] as? String ?? "",
                subtitle: row["subtitle"] as? String ?? "",
                isLive: (row["isLive"] as? NSNumber)?.boolValue ?? false
            )
        }
    }
}
