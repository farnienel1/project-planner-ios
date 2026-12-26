//
//  TimesheetListListening.swift
//  Project Planner
//
//  RULEBOOK §2 (`LIVE_COLLECTIONS` `timesheets`): Awaiting, Signed off, Exported, their counts and My Timesheets follow what
//  other people sign, sign off and export while they are on the screen (web `useLiveTimesheetList`). The listeners ask
//  exactly the queries the list's own load asks, and start once it has loaded: a change runs that load again, which
//  Firestore then answers without reading again. An open list costs its one load and one read per timesheet that changes.
//  App plumbing only: which sheet is in which list stays the load's and the rulebook's.
//

import SwiftUI
@preconcurrency import FirebaseFirestore

/// The queries one timesheet list loads.
struct TimesheetListQueries: Equatable {
    enum Entry: Equatable {
        /// `userId in` (up to ten ids).
        case people([String])
        /// `userId ==`.
        case person(String)
        /// Sheets stored without `userId`: the document ids of one person.
        case documents(String)
        /// `weekStartKey ==`, admins.
        case payRun(String)
        /// Every exported sheet of the company.
        case exported

        var key: String {
            switch self {
            case .people(let ids): return "people.\(ids.joined(separator: ","))"
            case .person(let id): return "person.\(id)"
            case .documents(let id): return "documents.\(id)"
            case .payRun(let startDayKey): return "payRun.\(startDayKey)"
            case .exported: return "exported"
            }
        }

        func query(_ organization: DocumentReference) -> Query {
            let settings = organization.collection("settings")
            switch self {
            case .people(let ids): return settings.whereField("userId", in: ids)
            case .person(let id): return settings.whereField("userId", isEqualTo: id)
            case .documents(let id):
                let prefix = "timesheet_\(id)_"
                return settings
                    .whereField(FieldPath.documentID(), isGreaterThanOrEqualTo: prefix)
                    .whereField(FieldPath.documentID(), isLessThan: prefix + FirebaseBackend.documentIdPrefixEnd)
            case .payRun(let startDayKey): return settings.whereField("weekStartKey", isEqualTo: startDayKey)
            case .exported: return settings.whereField("exportedAt", isNotEqualTo: NSNull())
            }
        }
    }

    private var planned: [Entry] = []
    /// Read person by person when the rules refuse the whole company's exported sheets.
    private var exportedPeople: [String] = []

    /// Nothing is listened to before the list has loaded.
    static let none = TimesheetListQueries()

    /// Awaiting, Signed off and Exported (`UserTimesheetQueueRulebook.refreshFromCloud`, `ExportedTimesheetHistoryLoader`).
    static func userTimesheets(userIds: [String], recentStartDayKeys: [String], exportedPeople: [String]) -> TimesheetListQueries {
        var seen = Set<String>()
        let ids = userIds.filter { !$0.isEmpty && seen.insert($0).inserted }
        var out = TimesheetListQueries()
        out.planned = stride(from: 0, to: ids.count, by: 10).map { .people(Array(ids[$0..<min($0 + 10, ids.count)])) }
        out.planned += recentStartDayKeys.map { .payRun($0) }
        out.planned.append(.exported)
        out.exportedPeople = exportedPeople
        return out
    }

    /// My Timesheets (`FirebaseBackend.listPersonTimesheetStates`).
    static func mine(ids: [String], includeDocumentPrefix: Bool) -> TimesheetListQueries {
        let unique = PersonTimesheetLookup.uniqueIds(ids)
        var out = TimesheetListQueries()
        out.planned = unique.prefix(1).map { .person($0) }
        out.planned += PersonTimesheetLookup.aliasChunks(unique).map { $0.count == 1 ? .person($0[0]) : .people($0) }
        if includeDocumentPrefix { out.planned += unique.map { .documents($0) } }
        return out
    }

    /// What to listen to, given the queries the rules `refused`: a refused group is asked person by person, as the load
    /// does, so one id nobody may read never stops the others.
    func entries(refused: Set<String>) -> [Entry] {
        var seen = Set<String>()
        return planned
            .flatMap { entry -> [Entry] in
                guard refused.contains(entry.key) else { return [entry] }
                switch entry {
                case .people(let ids): return ids.map { .person($0) }
                case .exported: return exportedPeople.map { .person($0) }
                default: return []
                }
            }
            .filter { !refused.contains($0.key) && seen.insert($0.key).inserted }
    }
}

/// When a list that changed elsewhere loads again: changes that arrive together give one load, one at a time, and none while
/// a finger is moving the list (the timer waits for the scrolling to end) or while `held`.
@MainActor
final class TimesheetListPace {
    private let after: TimeInterval
    private var timer: Timer?
    private var wanted = false
    private var loading = false
    var held: @MainActor () -> Bool = { false }
    var reload: @MainActor () async -> Void = {}

    init(after: TimeInterval = 0.8) { self.after = after }

    func changed() {
        wanted = true
        plan()
    }

    func stop() {
        wanted = false
        timer?.invalidate()
        timer = nil
    }

    private func plan() {
        guard wanted, timer == nil, !loading else { return }
        // `scheduledTimer` runs in the default mode only, so not while a scroll view follows a finger.
        timer = Timer.scheduledTimer(withTimeInterval: after, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in await self?.due() }
        }
    }

    private func due() async {
        guard timer != nil else { return }
        timer = nil
        guard wanted else { return }
        guard !held() else { return plan() }
        wanted = false
        loading = true
        await reload()
        loading = false
        plan()
    }
}

private struct ListensToTimesheetListsModifier: ViewModifier {
    let keyPrefix: String
    let firebaseBackend: FirebaseBackend
    let queries: TimesheetListQueries
    let held: @MainActor () -> Bool
    let reload: @MainActor () async -> Void

    @State private var refused: Set<String> = []
    @State private var pace = TimesheetListPace()

    func body(content: Content) -> some View {
        content
            .listensWhileOpen(
                "timesheets",
                keyPrefix: keyPrefix,
                firebaseBackend: firebaseBackend,
                queries: queries.entries(refused: refused).map { entry in (key: entry.key, query: { entry.query($0) }) },
                onRefused: { refused.insert($0) },
                onRows: { _, _ in pace.changed() }
            )
            .onAppear(perform: use)
            .onChange(of: queries) { _, _ in use() }
            .onDisappear { pace.stop() }
    }

    private func use() {
        pace.held = held
        pace.reload = reload
    }
}

extension View {
    /// Runs `reload` when somebody changes a timesheet of this list while it is on the screen, never while `held`.
    func listensToTimesheetLists(
        keyPrefix: String,
        firebaseBackend: FirebaseBackend,
        queries: TimesheetListQueries,
        held: @escaping @MainActor () -> Bool = { false },
        reload: @escaping @MainActor () async -> Void
    ) -> some View {
        modifier(ListensToTimesheetListsModifier(
            keyPrefix: keyPrefix, firebaseBackend: firebaseBackend, queries: queries, held: held, reload: reload
        ))
    }
}
