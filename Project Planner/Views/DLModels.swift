//
//  DLModels.swift
//  Project Planner — Deadlines
//
//  DROP-IN FILE. Models + derived logic for the Deadlines tab.
//  Depends on HSTheme.swift only (for Color tokens). No services, no persistence.
//
//  The important idea in this file is that almost nothing about a deadline's
//  appearance is stored. Urgency, risk and slippage are all COMPUTED from the
//  dates and the progress figure, so a deadline can never sit in the list
//  claiming to be "on track" because somebody forgot to update a status field.
//

import SwiftUI
import Combine

// MARK: - Status
//
// Status is what a human set. Urgency (below) is what the calendar says.
// Keep them separate: a job can be "In progress" and "Overdue" at once.

enum DLStatus: String, CaseIterable, Identifiable, Hashable, Codable {
    case notStarted, inProgress, blocked, complete

    var id: String { rawValue }

    var label: String {
        switch self {
        case .notStarted: return "Not started"
        case .inProgress: return "In progress"
        case .blocked:    return "Blocked"
        case .complete:   return "Complete"
        }
    }

    var icon: String {
        switch self {
        case .notStarted: return "circle.dashed"
        case .inProgress: return "circle.lefthalf.filled"
        case .blocked:    return "exclamationmark.octagon.fill"
        case .complete:   return "checkmark.circle.fill"
        }
    }
}

// MARK: - Urgency
//
// Derived from the due date every time it is read. Never stored.

enum DLUrgency: Hashable {
    case complete
    case blocked
    case overdue(days: Int)
    case today
    case tomorrow
    case soon(days: Int)      // 2–3 days
    case thisWeek(days: Int)  // 4–7 days
    case later(days: Int)

    /// The one-line phrase shown on the card, e.g. "3 days overdue", "Due in 4 days".
    var phrase: String {
        switch self {
        case .complete:          return "Complete"
        case .blocked:           return "Blocked"
        case .overdue(let d):    return d == 1 ? "1 day overdue" : "\(d) days overdue"
        case .today:             return "Due today"
        case .tomorrow:          return "Due tomorrow"
        case .soon(let d):       return "Due in \(d) days"
        case .thisWeek(let d):   return "Due in \(d) days"
        case .later(let d):      return d > 60 ? "Due in \(d / 7) weeks" : "Due in \(d) days"
        }
    }

    /// Short form for the countdown pill on the right of a card.
    var pillText: String {
        switch self {
        case .complete:          return "Done"
        case .blocked:           return "Held"
        case .overdue(let d):    return "+\(d)d"
        case .today:             return "Today"
        case .tomorrow:          return "1d"
        case .soon(let d),
             .thisWeek(let d):   return "\(d)d"
        case .later(let d):      return d > 60 ? "\(d / 7)w" : "\(d)d"
        }
    }

    var accent: Color {
        switch self {
        case .complete:              return HS.green
        case .blocked:               return HS.violet
        case .overdue:               return HS.red
        case .today, .tomorrow:      return HS.amber
        case .soon:                  return HS.amber
        case .thisWeek:              return HS.blue
        case .later:                 return HS.slate
        }
    }

    var tint: Color {
        switch self {
        case .complete:              return HS.greenBg
        case .blocked:               return HS.violetBg
        case .overdue:               return HS.redBg
        case .today, .tomorrow:      return HS.amberBg
        case .soon:                  return HS.amberBg
        case .thisWeek:              return HS.blueBg
        case .later:                 return HS.neutralBg
        }
    }

    /// Sort weight so the list always leads with what is on fire.
    var rank: Int {
        switch self {
        case .overdue:  return 0
        case .today:    return 1
        case .tomorrow: return 2
        case .soon:     return 3
        case .thisWeek: return 4
        case .blocked:  return 5
        case .later:    return 6
        case .complete: return 7
        }
    }

    var isOverdue: Bool { if case .overdue = self { return true }; return false }
}

// MARK: - Audit trail
//
// Every change to a date is recorded with a reason. On site the question that
// matters six months later is never "when is it due" but "when did it move,
// who moved it and why". The UI surfaces this on the detail sheet.

struct DLChange: Identifiable, Hashable {
    enum Kind: Hashable {
        /// `due` / `from` nil: the deadline had no due date then (RULEBOOK 1.164.0, owner 24 Dec), never today's date.
        case created(due: Date?)
        case rescheduled(from: Date?, to: Date, reason: String)
        case progress(to: Int)
        case status(to: DLStatus)
        case note(String)
        case completed(on: Date)
        case assigned(to: String)
        case fileAttached(name: String)
        case siteAuditAttached(name: String)
    }

    var id: UUID = UUID()
    var at: Date
    var author: String
    var kind: Kind

    var icon: String {
        switch kind {
        case .created:     return "plus.circle.fill"
        case .rescheduled: return "calendar.badge.exclamationmark"
        case .progress:    return "chart.bar.fill"
        case .status:      return "arrow.triangle.2.circlepath"
        case .note:        return "text.bubble.fill"
        case .completed:   return "checkmark.seal.fill"
        case .assigned:    return "person.fill.badge.plus"
        case .fileAttached, .siteAuditAttached: return "paperclip"
        }
    }

    var tint: Color {
        switch kind {
        case .rescheduled: return HS.amber
        case .completed:   return HS.green
        case .status:      return HS.violet
        case .progress:    return HS.blue
        default:           return HS.slate
        }
    }

    var line: String {
        switch kind {
        case .created(let due):
            guard let due else { return "Created" }
            return "Created, due \(DLFormat.day(due))"
        case .rescheduled(let from, let to, let reason):
            // The first due date of a deadline that had none (web's words).
            guard let from else { return "Moved → \(DLFormat.day(to)) · \(reason)" }
            let dir = to > from ? "Pushed" : "Pulled forward"
            return "\(dir) \(DLFormat.day(from)) → \(DLFormat.day(to)) · \(reason)"
        case .progress(let pct):
            return "Progress updated to \(pct)%"
        case .status(let s):
            return "Marked \(s.label.lowercased())"
        case .note(let text):
            return text
        case .completed(let on):
            return "Completed on \(DLFormat.day(on))"
        case .assigned(let who):
            return "Assigned to \(who)"
        case .fileAttached(let name):
            return "Attached file · \(name)"
        case .siteAuditAttached(let name):
            return "Attached site audit · \(name)"
        }
    }
}

/// A person who can be assigned to a deadline. `id` is the app user id.
struct DLPerson: Identifiable, Hashable {
    let id: String
    var name: String
    var subtitle: String
    var isLive: Bool
}

/// Lightweight site-audit row used by the deadline editor (keeps Deadlines files off Site Audit types).
struct DLSiteAuditRef: Identifiable, Hashable {
    let id: UUID
    var title: String
    var typeLabel: String
    var date: Date
    var itemCount: Int
    var authorName: String
    var jobLine: String
}

// MARK: - The deadline

struct DLDeadline: Identifiable, Hashable {
    var id: UUID = UUID()

    // What and where
    var title: String                 // "3rd Floor WC 1st Fix"
    var location: String?             // "3rd Floor"  — the first floor (older builds read only this)
    /// RULEBOOK 1.92.0: every floor the deadline is on (`parseDeadlineItem` `locations`; empty on items built before).
    var locations: [String] = []
    var trade: String?                // "Plumbing & Gas" — matches the H&S Trade enum labels
    var detail: String?               // free text shown on the detail sheet

    // When
    var start: Date?                  // optional; enables the pacing bar
    /// Nil when none is stored: shown as "No due date" and saved as none (RULEBOOK 1.164.0, owner 24 Dec), never today.
    var due: Date?
    var completedAt: Date?

    // Who
    var assignees: [String] = []      // display names for cards / history
    var assigneeUserIds: [String] = [] // app user ids — visibility, notify, picker
    var company: String?              // "Hydro M&E Ltd"

    // How it is going
    var status: DLStatus = .notStarted
    var progress: Double = 0          // 0...1, manually set
    var isCritical: Bool = false      // on the critical path — slipping this slips the job
    var dependsOn: [UUID] = []        // predecessors
    var blockedReason: String?

    // Bookkeeping
    var reminderDaysBefore: Int? = 2
    var originalDue: Date?            // set the first time it is rescheduled
    var history: [DLChange] = []

    // The deadline belongs to a Project or a Small Work; the tab is shared.
    var contextKind: String = "Project"
    var projectId: UUID? = nil
    var createdByUserId: String = ""

    // One upload (snag list / drawing / PDF) and one site audit.
    var fileURL: String? = nil
    var fileName: String? = nil
    var siteAuditId: UUID? = nil
    var siteAuditTitle: String? = nil
}

// MARK: - Derived logic
//
// All of it pure, all of it testable, none of it stored.

extension DLDeadline {

    /// RULEBOOK 1.23.0 §23 `CanonicalBusinessEngine.deadlineUrgency` on the organisation day (memoised per status, due
    /// day and today). `later(0)` only when the script did not answer.
    func urgency(now: Date = Date()) -> DLUrgency {
        guard let answer = CanonicalBusinessEngine.deadlineUrgency(status: status.rawValue, due: due, now: now) else {
            return .later(days: 0)
        }
        switch answer.kind {
        case "complete": return .complete
        case "blocked": return .blocked
        case "overdue": return .overdue(days: answer.days)
        case "today": return .today
        case "tomorrow": return .tomorrow
        case "soon": return .soon(days: answer.days)
        case "thisWeek": return .thisWeek(days: answer.days)
        default: return .later(days: answer.days)
        }
    }

    /// The urgency in words; "No due date" for an open deadline that has none.
    func urgencyPhrase(now: Date = Date()) -> String {
        let answer = urgency(now: now)
        if due == nil, case .later = answer { return "No due date" }
        return answer.phrase
    }

    /// Where the deadline comes in an order by due date: one with no due date last.
    var dueOrder: Date { due ?? .distantFuture }

    /// When the deadline was added (its "created" history entry), else nil. Read by `deadlineDisplay` as the start of
    /// the pace line when the deadline has no start date.
    var createdAt: Date? {
        for change in history.reversed() { if case .created = change.kind { return change.at } }
        return nil
    }

    /// The fields `deadlineDisplay` reads (RULEBOOK 1.94.0 §23).
    var displayInput: RulebookDeadlineDisplayInput {
        RulebookDeadlineDisplayInput(status: status.rawValue, progress: progress, due: due, start: start,
                                     createdAt: createdAt, completedAt: completedAt, title: title)
    }

    /// RULEBOOK 1.94.0 §23 `CanonicalBusinessEngine.deadlineDisplay`: status, colour, tab, group and words, on the
    /// organisation day. When the script did not answer: no colour, no words, listed under Later (or Completed).
    func display(now: Date = Date()) -> RulebookDeadlineDisplay {
        if let answer = CanonicalBusinessEngine.deadlineDisplay(displayInput, now: now) { return answer }
        let done = status == .complete
        return RulebookDeadlineDisplay(status: done ? "met" : "onTrack", statusLabel: "", tone: "grey",
                                       group: done ? "completed" : "later", tabs: done ? ["all", "completed"] : ["all"],
                                       daysRemaining: nil, dueText: "", pill: "", progressPercent: progressPercent,
                                       expectedPercent: nil, paceText: nil)
    }

    /// The day beside the words: the due day, or the day a completed deadline was finished (owner 24 Dec); "" for none.
    func dayText(now: Date = Date()) -> String {
        CanonicalBusinessEngine.deadlineCardDayText(displayInput, now: now) ?? due.map { DLFormat.full($0) } ?? ""
    }

    /// RULEBOOK 1.94.0 §23 `deadlineMovedNote(originalDue, due)`: "Moved 1 day from 27 Nov"; "" when it never moved.
    var movedNote: String {
        guard let due else { return "" }
        return CanonicalBusinessEngine.deadlineMovedNote(from: originalDue, to: due) ?? ""
    }

    var timesRescheduled: Int {
        history.filter { if case .rescheduled = $0.kind { return true }; return false }.count
    }

    var progressPercent: Int { Int((progress * 100).rounded()) }

    var initialsForAssignees: [String] {
        assignees.map { name in
            name.split(separator: " ").prefix(2).compactMap { $0.first.map(String.init) }.joined().uppercased()
        }
    }

    /// Every floor the deadline is on: `locations`, else the single `location` (RULEBOOK 1.92.0).
    var floors: [String] {
        if !locations.isEmpty { return locations }
        if let location, !location.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [location] }
        return []
    }

    /// Fallback for `deadlineFloorGroup` when the script did not answer: the floor, "Multiple floors", or "".
    static func localFloorGroup(_ floors: [String]) -> String {
        var unique: [String] = []
        for floor in floors.map({ $0.trimmingCharacters(in: .whitespaces) }) where !floor.isEmpty
            && !unique.contains(where: { $0.caseInsensitiveCompare(floor) == .orderedSame }) {
            unique.append(floor)
        }
        if unique.isEmpty { return "" }
        return unique.count == 1 ? unique[0] : "Multiple floors"
    }

    /// The floors joined for display, nil when none.
    var floorsText: String? { floors.isEmpty ? nil : floors.joined(separator: ", ") }

    /// `CanonicalBusinessEngine.deadlineOnLocation`; a case-insensitive match only when the script did not answer.
    func isOn(floor: String) -> Bool {
        CanonicalBusinessEngine.deadlineOnLocation(location: location, locations: locations, on: floor)
            ?? floors.contains { $0.caseInsensitiveCompare(floor) == .orderedSame }
    }

    /// One-line summary used by the widget/notification copy and the share sheet.
    func summaryLine(now: Date = Date()) -> String {
        let where_ = floorsText.map { "\($0) · " } ?? ""
        return "\(where_)\(title) — \(urgencyPhrase(now: now))"
    }
}

// MARK: - Formatting

enum DLFormat {
    private static let dayFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "d MMM"; return f
    }()
    private static let fullFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "EEE d MMM yyyy"; return f
    }()
    private static let weekdayFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "EEEEE"; return f   // single letter
    }()
    private static let dayNumFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "d"; return f
    }()
    private static let timeFmt: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "d MMM, HH:mm"; return f
    }()

    static func day(_ d: Date)     -> String { dayFmt.string(from: d) }
    static func full(_ d: Date)    -> String { fullFmt.string(from: d) }
    static func weekday(_ d: Date) -> String { weekdayFmt.string(from: d) }
    static func dayNum(_ d: Date)  -> String { dayNumFmt.string(from: d) }
    static func stamp(_ d: Date)   -> String { timeFmt.string(from: d) }

    static func weekCommencing(_ d: Date) -> String {
        let cal = OrganizationRulebookContext.calendar
        let start = cal.date(from: cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: d)) ?? d
        return "W/C \(day(start))"
    }
}

// MARK: - Grouping
//
// Site managers do not think in one list. They think "what is late", then
// "what is happening on the third floor", then "what have I got the sparks
// booked for". Three groupings, one list.

enum DLGrouping: String, CaseIterable, Identifiable, Hashable {
    case date, location, trade, assignee

    var id: String { rawValue }
    /// RULEBOOK 1.163.0 §23 `DEADLINE_GROUPINGS` (owner 24 Dec: "Due date" on every app).
    var label: String {
        CanonicalBusinessEngine.deadlineGroupings()?.first(where: { $0.key == rawValue })?.label ?? {
            switch self {
            case .date:     return "Due date"
            case .location: return "Floor / area"
            case .trade:    return "Trade"
            case .assignee: return "Who"
            }
        }()
    }
    var icon: String {
        switch self {
        case .date:     return "calendar"
        case .location: return "building.2.fill"
        case .trade:    return "wrench.and.screwdriver.fill"
        case .assignee: return "person.2.fill"
        }
    }
}

/// The list tabs (RULEBOOK 1.94.0 §23 `DEADLINE_TABS`); raw values are the rulebook tab keys.
enum DLFilter: String, CaseIterable, Identifiable, Hashable {
    case all, overdue, thisWeek, behindPace, completed

    var id: String { rawValue }
    var label: String {
        CanonicalBusinessEngine.deadlineTabs()?.first(where: { $0.key == rawValue })?.label ?? {
            switch self {
            case .all:        return "All"
            case .overdue:    return "Overdue"
            case .thisWeek:   return "This week"
            case .behindPace: return "Behind pace"
            case .completed:  return "Completed"
            }
        }()
    }
}

/// The Filter sheet's Sort (the deadlines spec: due; critical first; least progress first; trade; responsible). Due
/// date keeps each group's own order; the others reorder the deadlines inside each group, then by due date.
enum DLSort: String, CaseIterable, Identifiable, Hashable {
    case dueDate, criticalFirst, leastProgress, trade, responsible

    var id: String { rawValue }
    var label: String {
        switch self {
        case .dueDate:       return "Due date"
        case .criticalFirst: return "Critical first"
        case .leastProgress: return "Least progress first"
        case .trade:         return "Trade"
        case .responsible:   return "Responsible"
        }
    }
}

/// One person a deadline can be filtered by ("Responsible"): keyed by their app user id (without case), named from
/// the deadline's assignee names.
struct DLResponsibleOption: Identifiable, Hashable {
    let id: String
    let name: String
}

/// The Filter sheet's narrowing and sorting, pure so it can be tested. Display only: nothing here is stored.
enum DLFilterSort {
    /// The people on a deadline: each app user id (lower case) with the name at the same position, else the id; a
    /// name with no id is keyed by the name.
    static func responsible(of item: DLDeadline) -> [DLResponsibleOption] {
        var out: [DLResponsibleOption] = []
        for (i, rawId) in item.assigneeUserIds.enumerated() {
            let id = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { continue }
            let name = i < item.assignees.count ? item.assignees[i] : id
            out.append(DLResponsibleOption(id: "id:" + id.lowercased(), name: name))
        }
        if item.assignees.count > item.assigneeUserIds.count {
            for name in item.assignees[item.assigneeUserIds.count...] {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                out.append(DLResponsibleOption(id: "name:" + trimmed.lowercased(), name: trimmed))
            }
        }
        return out
    }

    /// Every person on the given deadlines, once each, by name.
    static func responsibleOptions(_ items: [DLDeadline]) -> [DLResponsibleOption] {
        var seen: [String: DLResponsibleOption] = [:]
        var order: [String] = []
        for item in items {
            for person in responsible(of: item) where seen[person.id] == nil {
                seen[person.id] = person
                order.append(person.id)
            }
        }
        return order.compactMap { seen[$0] }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Every floor on the given deadlines, once each (without case), in name order.
    static func locationOptions(_ items: [DLDeadline]) -> [String] {
        var unique: [String] = []
        for item in items {
            for floor in item.floors {
                let trimmed = floor.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty,
                      !unique.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else { continue }
                unique.append(trimmed)
            }
        }
        return unique.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Whether a deadline passes the sheet's filters. Empty strings mean "any". `responsibleIds` are every key the
    /// chosen person goes by (`DLResponsibleOption.id` form); `onFloor` is `deadlineOnLocation` (any of its floors).
    static func matches(_ item: DLDeadline,
                        trade: String,
                        location: String,
                        responsibleIds: Set<String>,
                        criticalOnly: Bool,
                        onFloor: (DLDeadline, String) -> Bool) -> Bool {
        if !trade.isEmpty && item.trade != trade { return false }
        if !location.isEmpty && !onFloor(item, location) { return false }
        if !responsibleIds.isEmpty && !responsible(of: item).contains(where: { responsibleIds.contains($0.id) }) {
            return false
        }
        if criticalOnly && !item.isCritical { return false }
        return true
    }

    /// The deadlines of one group in the chosen order. Due date returns them as given (each group's own order).
    static func sorted(_ items: [DLDeadline], by sort: DLSort) -> [DLDeadline] {
        func text(_ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        /// Present values first, in name order; missing ones last.
        func compareText(_ a: String?, _ b: String?) -> ComparisonResult {
            switch (a, b) {
            case (nil, nil): return .orderedSame
            case (nil, _):   return .orderedDescending
            case (_, nil):   return .orderedAscending
            case let (x?, y?): return x.localizedCaseInsensitiveCompare(y)
            }
        }
        func byDue(_ a: DLDeadline, _ b: DLDeadline) -> Bool {
            a.dueOrder == b.dueOrder ? a.title.localizedCaseInsensitiveCompare(b.title) == .orderedAscending : a.dueOrder < b.dueOrder
        }
        switch sort {
        case .dueDate:
            return items
        case .criticalFirst:
            return items.sorted { a, b in a.isCritical == b.isCritical ? byDue(a, b) : a.isCritical }
        case .leastProgress:
            return items.sorted { a, b in a.progress == b.progress ? byDue(a, b) : a.progress < b.progress }
        case .trade:
            return items.sorted { a, b in
                let order = compareText(text(a.trade), text(b.trade))
                return order == .orderedSame ? byDue(a, b) : order == .orderedAscending
            }
        case .responsible:
            return items.sorted { a, b in
                let order = compareText(text(a.assignees.first), text(b.assignees.first))
                return order == .orderedSame ? byDue(a, b) : order == .orderedAscending
            }
        }
    }
}

/// Colour for a rulebook `tone` (RULEBOOK 1.94.0 §23): red overdue, amber this week / behind pace / blocked, the
/// app primary on track, green met, grey the rest.
enum DLTone {
    static func color(_ tone: String) -> Color {
        switch tone {
        case "red":     return HS.red
        case "amber":   return HS.amber
        case "primary": return PPColor.brand
        case "green":   return HS.green
        default:        return HS.slate
        }
    }

    static func tint(_ tone: String) -> Color {
        switch tone {
        case "red":     return HS.redBg
        case "amber":   return HS.amberBg
        case "primary": return HS.blueBg
        case "green":   return HS.greenBg
        default:        return HS.neutralBg
        }
    }
}

struct DLGroup: Identifiable {
    let id: String
    let title: String
    let items: [DLDeadline]
    var accent: Color? = nil
}

/// One change a person made: the copy they changed (nil for a new deadline) and the deadline with the change.
struct DLDeadlineEdit {
    let from: DLDeadline?
    let to: DLDeadline
}

// MARK: - Store
//
// Swap the sample array for your real source. Everything below the `items`
// property is presentation logic the screens call directly.

@MainActor
final class DLStore: ObservableObject {

    @Published var items: [DLDeadline]
    @Published var grouping: DLGrouping = .date
    @Published var filter: DLFilter = .all
    @Published var search: String = ""
    @Published var tradeFilter: String = "All trades"
    /// Filter sheet: a floor ("" = every location), a person (`DLResponsibleOption.id`, "" = everyone), critical path
    /// only, and the sort. They narrow the list and timeline only; counts and the summary read `scopedItems`.
    @Published var locationFilter: String = ""
    @Published var responsibleFilter: String = ""
    @Published var criticalOnly: Bool = false
    @Published var sort: DLSort = .dueDate

    var now: Date = Date()
    /// When set (operative mode), stats and lists only include deadlines assigned to this user.
    var restrictToAssigneeUserId: String? = nil
    /// Called after every mutation so the host can persist + reschedule notifications.
    var onItemsChanged: (([DLDeadline], DLDeadlineEdit) -> Void)? = nil
    /// Remote document `updatedAt` from the last successful load/save. Used for first-writer-wins sync.
    var lastKnownUpdatedAt: Date? = nil

    init(items: [DLDeadline]) {
        self.items = items
    }

    /// Preview / sample store. Kept off the `items:` default argument so Swift
    /// does not evaluate `sample()` in a nonisolated context.
    convenience init() {
        self.init(items: Self.sample())
    }

    var scopedItems: [DLDeadline] {
        guard let uid = restrictToAssigneeUserId, !uid.isEmpty else { return items }
        // Every id the person goes by (`personIdSet`: former invite ids, same-email ids), without case, so a deadline
        // assigned to a ghost follows them once they get app access (RULEBOOK 1.92.0).
        let ids = Set(RulebookRosterSnapshot.personIds(forUserId: uid).map { $0.lowercased() } + [uid.lowercased()])
        return items.filter { item in item.assigneeUserIds.contains { ids.contains($0.lowercased()) } }
    }

    /// RULEBOOK 1.94.0 §23 `deadlineTabCounts` over the deadlines this person sees.
    var tabCounts: [String: Int] {
        CanonicalBusinessEngine.deadlineTabCounts(scopedItems.map(\.displayInput), now: now) ?? ["all": scopedItems.count]
    }

    /// RULEBOOK 1.94.0 §23 `deadlineSummaryLine`: "2 of 3 complete · 1 on time · Next: Fit-out, Fri 27 Nov".
    var summaryLine: String {
        CanonicalBusinessEngine.deadlineSummaryLine(scopedItems.map(\.displayInput), now: now) ?? ""
    }

    var trades: [String] {
        ["All trades"] + Set(scopedItems.compactMap(\.trade)).sorted()
    }

    var locationOptions: [String] { DLFilterSort.locationOptions(scopedItems) }

    var responsibleOptions: [DLResponsibleOption] { DLFilterSort.responsibleOptions(scopedItems) }

    /// How many of Trade, Location, Responsible and Critical path only are on (the Filter button's count).
    var activeFilterCount: Int {
        (tradeFilter != "All trades" ? 1 : 0) + (locationFilter.isEmpty ? 0 : 1)
            + (responsibleFilter.isEmpty ? 0 : 1) + (criticalOnly ? 1 : 0)
    }

    /// Search or any sheet filter is on (web #468: the empty state then offers Clear filters).
    var isNarrowed: Bool {
        activeFilterCount > 0 || !search.isEmpty
    }

    /// "Clear filters" (web #468): search, Trade, Location, Responsible and Critical path only all off. Sort stays.
    func clearFilters() {
        search = ""
        tradeFilter = "All trades"
        locationFilter = ""
        responsibleFilter = ""
        criticalOnly = false
    }

    /// Every key the chosen person goes by: their id, plus their other ids (`personIdSet`, as `scopedItems`).
    private var responsibleKeys: Set<String> {
        guard !responsibleFilter.isEmpty else { return [] }
        guard responsibleFilter.hasPrefix("id:") else { return [responsibleFilter] }
        let uid = String(responsibleFilter.dropFirst(3))
        let ids = RulebookRosterSnapshot.personIds(forUserId: uid).map { "id:" + $0.lowercased() }
        return Set(ids + [responsibleFilter])
    }

    private var filtered: [DLDeadline] {
        let keys = responsibleKeys
        return scopedItems.filter { item in
            // Segment
            if filter != .all && !item.display(now: now).tabs.contains(filter.rawValue) { return false }
            // Filter sheet: Trade, Location (any of its floors), Responsible, Critical path only
            if !DLFilterSort.matches(item,
                                     trade: tradeFilter == "All trades" ? "" : tradeFilter,
                                     location: locationFilter,
                                     responsibleIds: keys,
                                     criticalOnly: criticalOnly,
                                     onFloor: { $0.isOn(floor: $1) }) { return false }
            // Search covers title, location, trade and assignee
            if !search.isEmpty {
                let hay = [item.title, item.floors.joined(separator: " "), item.trade ?? "",
                           item.company ?? "", item.assignees.joined(separator: " ")]
                    .joined(separator: " ").lowercased()
                if !hay.contains(search.lowercased()) { return false }
            }
            return true
        }
    }

    /// The grouped, sorted list the screen renders.
    func groups() -> [DLGroup] {
        let list = filtered
        let grouped: [DLGroup]
        switch grouping {
        case .date:     grouped = dateGroups(list)
        case .location: grouped = floorGroups(list)
        case .trade:    grouped = keyed(list, key: { $0.trade ?? "No trade" }, icon: nil)
        case .assignee: grouped = keyed(list, key: { $0.assignees.first ?? "Unassigned" }, icon: nil)
        }
        guard sort != .dueDate else { return grouped }
        return grouped.map { DLGroup(id: $0.id, title: $0.title, items: DLFilterSort.sorted($0.items, by: sort), accent: $0.accent) }
    }

    /// Date grouping: the rulebook groups in order (RULEBOOK 1.94.0 §23 `DEADLINE_GROUPS` — Overdue, This week, Next
    /// week, Later, Completed), each deadline in the one `deadlineDisplay` gives it, earliest due first.
    private func dateGroups(_ list: [DLDeadline]) -> [DLGroup] {
        let order = CanonicalBusinessEngine.deadlineGroups() ?? [
            (key: "overdue", label: "Overdue"), (key: "thisWeek", label: "This week"), (key: "nextWeek", label: "Next week"),
            (key: "later", label: "Later"), (key: "completed", label: "Completed"),
        ]
        let byGroup = Dictionary(grouping: list, by: { $0.display(now: now).group })
        return order.compactMap { group -> DLGroup? in
            guard let items = byGroup[group.key], !items.isEmpty else { return nil }
            return DLGroup(id: group.key, title: group.label,
                           items: items.sorted { $0.dueOrder < $1.dueOrder },
                           accent: Self.groupAccent(group.key))
        }
    }

    /// Group header colour from the group's meaning (overdue red, this week amber, completed green, else grey).
    static func groupAccent(_ group: String) -> Color {
        switch group {
        case "overdue":   return HS.red
        case "thisWeek":  return HS.amber
        case "completed": return HS.green
        default:          return HS.slate
        }
    }

    /// Floor grouping (RULEBOOK 1.93.0, owner 25 Nov): a deadline on one floor is listed under that floor, one on
    /// two or more floors once under "Multiple floors" (`deadlineFloorGroup`), one with none under "Unassigned area".
    private func floorGroups(_ list: [DLDeadline]) -> [DLGroup] {
        let rows: [(String, DLDeadline)] = list.map { item in
            let group = CanonicalBusinessEngine.deadlineFloorGroup(location: item.location, locations: item.locations)
                ?? DLDeadline.localFloorGroup(item.floors)
            return (group.isEmpty ? "Unassigned area" : group, item)
        }
        return Dictionary(grouping: rows, by: { $0.0 })
            .map { k, pairs in
                DLGroup(id: k, title: k, items: pairs.map { $0.1 }.sorted {
                    $0.urgency(now: now).rank == $1.urgency(now: now).rank
                        ? $0.dueOrder < $1.dueOrder
                        : $0.urgency(now: now).rank < $1.urgency(now: now).rank
                })
            }
            .sorted { a, b in
                let ra = a.items.first?.urgency(now: now).rank ?? 99
                let rb = b.items.first?.urgency(now: now).rank ?? 99
                return ra == rb ? a.title < b.title : ra < rb
            }
    }

    private func keyed(_ list: [DLDeadline],
                       key: (DLDeadline) -> String,
                       icon: String?) -> [DLGroup] {
        Dictionary(grouping: list, by: key)
            .map { k, v in
                DLGroup(id: k,
                        title: k,
                        items: v.sorted {
                            $0.urgency(now: now).rank == $1.urgency(now: now).rank
                                ? $0.dueOrder < $1.dueOrder
                                : $0.urgency(now: now).rank < $1.urgency(now: now).rank
                        })
            }
            .sorted { a, b in
                // Groups containing the most urgent item float to the top.
                let ra = a.items.first?.urgency(now: now).rank ?? 99
                let rb = b.items.first?.urgency(now: now).rank ?? 99
                return ra == rb ? a.title < b.title : ra < rb
            }
    }

    /// Timeline rows: every deadline the chosen filter lists (complete ones included under All and Complete, drawn
    /// marked complete), sorted by start then due. The segment filter alone decides what shows, as in the list, except
    /// that a deadline with no due date is off the timeline (owner 24 Dec).
    func timelineItems() -> [DLDeadline] {
        filtered.filter { $0.due != nil }.sorted { ($0.start ?? $0.dueOrder) < ($1.start ?? $1.dueOrder) }
    }

    func predecessors(of item: DLDeadline) -> [DLDeadline] {
        items.filter { item.dependsOn.contains($0.id) }
    }

    func dependents(of item: DLDeadline) -> [DLDeadline] {
        items.filter { $0.dependsOn.contains(item.id) }
    }

    // MARK: Mutations

    func reschedule(_ item: DLDeadline, to newDate: Date, reason: String, author: String) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        let before = items[i]
        let old = items[i].due
        if items[i].originalDue == nil { items[i].originalDue = old }
        items[i].due = newDate
        items[i].history.insert(
            DLChange(at: Date(), author: author,
                     kind: .rescheduled(from: old, to: newDate, reason: reason)),
            at: 0)
        notifyChange(from: before, to: items[i])
    }

    func setProgress(_ item: DLDeadline, to pct: Int, author: String) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        let before = items[i]
        items[i].progress = Double(pct) / 100
        if pct > 0 && items[i].status == .notStarted { items[i].status = .inProgress }
        items[i].history.insert(DLChange(at: Date(), author: author, kind: .progress(to: pct)), at: 0)
        notifyChange(from: before, to: items[i])
    }

    func complete(_ item: DLDeadline, author: String) {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return }
        let before = items[i]
        items[i].status = .complete
        items[i].progress = 1
        items[i].completedAt = Date()
        items[i].history.insert(DLChange(at: Date(), author: author, kind: .completed(on: Date())), at: 0)
        notifyChange(from: before, to: items[i])
    }

    /// RULEBOOK 1.95.0 §23 Reopen: progress and status from `deadlineReopenFields` (the last progress before it was
    /// completed), the completed date cleared, and one status change plus the rulebook note ("Reopened at 50%").
    /// Returns false (nothing changed) when the rule did not answer.
    @discardableResult
    func reopen(_ item: DLDeadline, author: String) -> Bool {
        guard let i = items.firstIndex(where: { $0.id == item.id }) else { return false }
        let history: [(type: String, progress: Int?)] = items[i].history.reversed().map { change in
            switch change.kind {
            case .progress(let pct): return (type: "progress", progress: pct)
            case .completed:         return (type: "completed", progress: nil)
            default:                 return (type: "other", progress: nil)
            }
        }
        guard let fields = CanonicalBusinessEngine.deadlineReopenFields(history: history) else { return false }
        let now = Date()
        let before = items[i]
        items[i].status = fields.status
        items[i].progress = Double(fields.progressPercent) / 100
        items[i].completedAt = nil
        items[i].history.insert(DLChange(at: now, author: author, kind: .status(to: fields.status)), at: 0)
        items[i].history.insert(DLChange(at: now, author: author, kind: .note(fields.note)), at: 0)
        notifyChange(from: before, to: items[i])
        return true
    }

    /// `opened`: the copy the Edit form was opened on. The list may have refreshed since with somebody else's change.
    func upsert(_ item: DLDeadline, opened: DLDeadline? = nil) {
        var before: DLDeadline?
        if let i = items.firstIndex(where: { $0.id == item.id }) {
            before = items[i]
            items[i] = item
        } else {
            items.insert(item, at: 0)
        }
        notifyChange(from: opened ?? before, to: item)
    }

    func replaceAll(_ newItems: [DLDeadline]) {
        items = newItems
    }

    private func notifyChange(from before: DLDeadline?, to after: DLDeadline) {
        onItemsChanged?(items, DLDeadlineEdit(from: before, to: after))
    }
}

// MARK: - Sample data
//
// Dated relative to today so the previews always show a live spread of
// overdue / due / upcoming rather than going stale.

extension DLStore {
    static func sample() -> [DLDeadline] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        func d(_ offset: Int) -> Date { cal.date(byAdding: .day, value: offset, to: today)! }

        let firstFix = DLDeadline(
            title: "3rd Floor WC 1st Fix",
            location: "3rd Floor",
            trade: "Plumbing & Gas",
            detail: "Carcass all WC pods, soil connections tested and capped ready for boarding.",
            start: d(-10), due: d(4),
            assignees: ["Dan Whelan", "Marek Kowal"],
            company: "Hydro M&E Ltd",
            status: .inProgress, progress: 0.45, isCritical: true,
            history: [
                DLChange(at: d(-1), author: "Farnie Nel", kind: .progress(to: 45)),
                DLChange(at: d(-10), author: "Farnie Nel", kind: .created(due: d(4)))
            ])

        let boarding = DLDeadline(
            title: "3rd Floor WC Boarding",
            location: "3rd Floor",
            trade: "Drylining",
            start: d(4), due: d(11),
            assignees: ["Tomas Silva"],
            company: "Linex Interiors",
            status: .notStarted, progress: 0,
            dependsOn: [firstFix.id])

        return [
            firstFix,
            boarding,
            DLDeadline(title: "2nd Floor Containment Complete",
                       location: "2nd Floor", trade: "Electrical",
                       start: d(-18), due: d(-3),
                       assignees: ["Ryan Cole"], company: "Voltix Electrical",
                       status: .inProgress, progress: 0.8, isCritical: true,
                       originalDue: d(-8),
                       history: [
                        DLChange(at: d(-9), author: "Farnie Nel",
                                 kind: .rescheduled(from: d(-8), to: d(-3),
                                                    reason: "Cable tray delivery short")),
                        DLChange(at: d(-18), author: "Farnie Nel", kind: .created(due: d(-8)))
                       ]),
            DLDeadline(title: "Riser 2 Fire Stopping Sign-off",
                       location: "Risers", trade: "General",
                       start: d(-6), due: d(0),
                       assignees: ["Ellie Marsh"], company: "RED Construction",
                       status: .inProgress, progress: 0.6),
            DLDeadline(title: "Level 1 Screed Pour",
                       location: "1st Floor", trade: "Groundworks",
                       start: d(-2), due: d(1),
                       assignees: ["Paul Enright"], company: "Castle Screeds",
                       status: .blocked, progress: 0.2,
                       blockedReason: "Awaiting UFH pressure test certificate"),
            DLDeadline(title: "Roof Edge Protection Strike",
                       location: "Roof", trade: "Scaffolding",
                       start: d(6), due: d(14),
                       assignees: ["Jonno Peart"], company: "Apex Access",
                       status: .notStarted, progress: 0),
            DLDeadline(title: "Ground Floor Reception Joinery",
                       location: "Ground Floor", trade: "Joinery",
                       start: d(2), due: d(21),
                       assignees: ["Sam Idris"], company: "Fineline Joinery",
                       status: .notStarted, progress: 0),
            DLDeadline(title: "2nd Floor WC 1st Fix",
                       location: "2nd Floor", trade: "Plumbing & Gas",
                       start: d(-24), due: d(-12), completedAt: d(-13),
                       assignees: ["Dan Whelan"], company: "Hydro M&E Ltd",
                       status: .complete, progress: 1,
                       history: [DLChange(at: d(-13), author: "Dan Whelan", kind: .completed(on: d(-13)))])
        ]
    }
}
