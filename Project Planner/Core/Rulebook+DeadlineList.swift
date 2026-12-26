import Foundation

// RULEBOOK 1.163.0–1.164.0 §23 "A job's deadline list": `deadlineList(input)`. Display only: nothing here is stored.
// `DLStore` gives the rule the deadlines with the tab, search and Filter sheet on screen; it narrows them, puts them in sections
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
    /// 1.187.0: the chosen trade as the Filter sheet lists it ("electrical" chosen, "Electrical" listed).
    var tradeValue: String = ""
}

/// The search and the Filter sheet, as `deadlineList` takes them: "" is off.
nonisolated struct RulebookDeadlineNarrowing: Hashable, Sendable {
    var search = ""
    var trade = ""
    var location = ""
    /// A `value` of `deadlineResponsibleOptions`.
    var responsible = ""
    var criticalOnly = false
}

extension CanonicalBusinessEngine {
    /// `items` as `parseDeadlineItem` gives them (`DLDeadline.listItem`), in any order. `tab`, `grouping` and `sort` are
    /// keys of `DEADLINE_TABS`, `DEADLINE_GROUPINGS` and `DEADLINE_SORTS`. Nil when the script did not answer.
    nonisolated static func deadlineList(
        items: [[String: Any]],
        tab: String,
        grouping: String,
        sort: String,
        narrowing: RulebookDeadlineNarrowing = RulebookDeadlineNarrowing(),
        roster: [[String: Any]] = [],
        now: Date = Date(),
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> RulebookDeadlineList? {
        let input: [String: Any] = [
            "items": items,
            "tab": tab,
            "grouping": grouping,
            "sort": sort,
            "search": narrowing.search,
            "trade": narrowing.trade,
            "location": narrowing.location,
            "responsible": narrowing.responsible,
            "criticalOnly": narrowing.criticalOnly,
            "roster": roster,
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
            ),
            tradeValue: answer["tradeValue"] as? String ?? narrowing.trade
        )
    }
}

extension CanonicalBusinessEngine {
    /// "All trades", then every trade in use, once whatever its capitals, by name.
    nonisolated static func deadlineTradeOptions(_ items: [[String: Any]]) -> [String] {
        callJSON("deadlineTradeOptions", arguments: [items]) as? [String] ?? []
    }

    /// `deadlineFormTrades` (RULEBOOK 1.187.0 §23): the trades the New and Edit deadline form offers, "General" first. The
    /// deadline's own trade comes before them when it is spelled like none, so saving something else never changes it.
    nonisolated static func deadlineFormTrades(_ current: String?) -> [String] {
        callJSON("deadlineFormTrades", arguments: [current ?? ""]) as? [String] ?? []
    }

    /// Every floor / area in use, once whatever its capitals, by name (without the rule's own "All locations" first).
    nonisolated static func deadlineLocationOptions(_ items: [[String: Any]]) -> [String] {
        Array((callJSON("deadlineLocationOptions", arguments: [items]) as? [String] ?? []).dropFirst())
    }

    /// Everybody responsible once, by name (without the rule's own "Everyone" first): with the roster, somebody filed under
    /// two ids is one.
    nonisolated static func deadlineResponsibleOptions(_ items: [[String: Any]], roster: [[String: Any]]) -> [(value: String, label: String)] {
        let rows = callJSON("deadlineResponsibleOptions", arguments: [items, roster]) as? [[String: Any]] ?? []
        return rows.dropFirst().compactMap { row in
            guard let value = row["value"] as? String, let label = row["label"] as? String else { return nil }
            return (value: value, label: label)
        }
    }

    /// The `deadlineHistoryLines` words of one move: "Moved 3 days from 27 Nov → 30 Nov · Weather", "Brought forward 2 days
    /// from …". Nil when the script did not answer.
    nonisolated static func deadlineMovedHistoryLine(
        from: Date?,
        to: Date,
        at: Date,
        reason: String,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> String? {
        let change: [String: Any] = [
            "id": "",
            "type": "rescheduled",
            "author": "",
            "atMs": epochMilliseconds(at),
            "fromMs": from.map { epochMilliseconds($0) as Any } ?? NSNull(),
            "toMs": epochMilliseconds(to),
            "reason": reason,
        ]
        let rows = callJSON("deadlineHistoryLines", arguments: [["history": [change]], timeZone]) as? [[String: Any]]
        return rows?.first?["text"] as? String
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

extension DLDeadline {
    /// RULEBOOK 1.190.0 §23 `deadlineFormKept`: what this deadline holds that its form has no row for: the people on it who are
    /// no longer offered (deactivated, or gone), by the name stored with them, and the title of its site audit when that is not
    /// in the list (nil when it is, or when there is none). An edit keeps them until somebody takes them off.
    func keptOnForm(people: [DLPerson], audits: [DLSiteAuditRef]) -> (people: [DLPerson], auditTitle: String?) {
        guard !assigneeUserIds.isEmpty || siteAuditId != nil else { return ([], nil) }
        let input: [String: Any] = [
            "item": [
                "assigneeUserIds": assigneeUserIds, "assignees": assignees,
                "siteAuditId": RulebookJSON.orNull(siteAuditId?.uuidString), "siteAuditTitle": RulebookJSON.orNull(siteAuditTitle),
            ],
            "people": people.map { ["id": $0.id] },
            "audits": audits.map { ["id": $0.id.uuidString] },
        ]
        guard let answer = CanonicalBusinessEngine.callJSON("deadlineFormKept", arguments: [input]) as? [String: Any] else { return ([], nil) }
        let rows = (answer["people"] as? [[String: Any]] ?? []).compactMap { row -> DLPerson? in
            guard let id = row["id"] as? String else { return nil }
            return DLPerson(id: id, name: row["name"] as? String ?? "", subtitle: row["subtitle"] as? String ?? "", isLive: false)
        }
        let title = (answer["audit"] as? [String: Any]).map { ($0["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Attached site audit" }
        return (rows, title)
    }
}
