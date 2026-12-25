//
//  Rulebook+JobAccess.swift
//  Project Planner
//
//  Rulebook 1.10.0 (docs/RULEBOOK.md §2, §16, §17): who sees which job, who adds and edits jobs and their manager
//  lists, who writes which booking, the job and booking queries an app may run (Firestore rules are not filters),
//  and what Daily Overview and warnings cover for a viewer. Web `lib/canonical/staffAccess.ts`, called through
//  `CanonicalBusinessEngine`; nothing is decided here.
//

import Foundation
import FirebaseAuth

// MARK: - The viewer

/// `JobAccessViewer`: the resolved role (`UserStore.staffAccountRole`), the account's Projects / Small works
/// add-edit-manage toggles for the open organisation, the Auth uid, every id of the person (`personIdSet`) and email.
nonisolated struct JobAccessViewer: Equatable, Sendable {
    var role: CanonicalBusinessEngine.CanonicalStaffAccountRole
    var projectsToggle: Bool
    var smallWorksToggle: Bool
    var uid: String
    var ids: [String]
    var email: String

    var json: [String: Any] {
        [
            "role": [
                "isSuperAdmin": role.isSuperAdmin,
                "isAdmin": role.isAdmin,
                "isManager": role.isManager,
                "isOperativeMode": role.isOperativeMode,
            ],
            "toggles": ["projects": projectsToggle, "smallWorks": smallWorksToggle],
            "uid": uid,
            "ids": ids,
            "email": email,
        ]
    }
}

extension JobAccessViewer {
    /// The viewer `leaveQueryPlan` takes (RULEBOOK 1.56.0 §9, owner answer 17 Nov Q2): the same viewer with
    /// `role.isOperativeMode` = `permissionLevelOf(user) == operative`, so a no-flag user and an admin with a stray
    /// operative-mode flag are never narrowed.
    nonisolated func leaveViewer(operativeLevel: Bool) -> JobAccessViewer {
        var copy = self
        copy.role.isOperativeMode = operativeLevel
        return copy
    }
}

/// `leaveQueryValues` result.
nonisolated struct RulebookLeaveQueryValues: Equatable, Sendable {
    let ids: [String]
    let emails: [String]
}

/// One `kind: 'own'` leave query: `userId in userIdValues OR operativeId in operativeIdValues` (each part's own list —
/// the emails are on `userId` only).
nonisolated struct RulebookOwnLeaveQuery: Equatable, Hashable, Sendable {
    let userIdValues: [String]
    let operativeIdValues: [String]

    /// Names the query in a listener target (values exactly as sent).
    var signature: String {
        "u:\(userIdValues.joined(separator: "+"))/o:\(operativeIdValues.joined(separator: "+"))"
    }
}

/// `leaveQueryPlan` result: the whole collection, or the viewer's own queries.
nonisolated struct RulebookLeaveQueryPlan: Equatable, Sendable {
    let readsEveryLeave: Bool
    let ownQueries: [RulebookOwnLeaveQuery]
}

/// What the leave reads run for the signed-in viewer in one organisation (RULEBOOK 1.56.0, `leaveQueryPlan`). App
/// plumbing over the script's answer; the decision is the script's.
nonisolated enum LeaveReadDecision: Equatable, Sendable {
    /// The whole `holidayBookings` collection (switch off or unread, or a viewer not at the operative level).
    case all
    /// Only these own queries, merged by document id — never the whole collection.
    case own([RulebookOwnLeaveQuery])
    /// No leave read at all (switch on and the viewer not known yet, an operative whose plan the script did not
    /// answer, or no uid).
    case nothing
    /// The switch is on, the viewer is at the operative level and the script did not answer: no leave read (never the
    /// whole collection); the screen says so (`unavailableMessage`) and the store tries again (review of #246).
    case unavailable

    /// What an operative sees when their leave plan could not be worked out.
    nonisolated static let unavailableMessage = "Couldn't load your leave — try again."

    /// True when the decision runs a read (the whole collection or own queries).
    var readsLeave: Bool {
        switch self {
        case .all, .own: return true
        case .nothing, .unavailable: return false
        }
    }

    var signature: String {
        switch self {
        case .all: return "all"
        case .nothing: return "nothing"
        case .unavailable: return "unavailable"
        case .own(let queries): return "own:" + queries.map(\.signature).joined(separator: ",")
        }
    }

    /// RULEBOOK 1.56.0 (owner decisions 17 Nov): the switch gates the narrowing — while `operativeOwnLeave` is off or
    /// not read yet everyone reads the whole collection exactly as before 1.56.0, without asking for a viewer. With it
    /// on: `leaveQueryPlan` for the viewer at their real level; no viewer yet → nothing; no answer → the whole
    /// collection for staff, `unavailable` for an operative (never the whole collection).
    nonisolated static func decide(
        viewer: JobAccessViewer?,
        operativeLevel: Bool,
        ownIds: [String],
        email: String?,
        operativeOwnLeave: Bool
    ) -> LeaveReadDecision {
        guard operativeOwnLeave else { return .all }
        guard let viewer else { return .nothing }
        let leaveViewer = viewer.leaveViewer(operativeLevel: operativeLevel)
        guard let plan = CanonicalBusinessEngine.leaveQueryPlan(
            leaveViewer,
            ownIds: ownIds,
            email: email,
            operativeOwnLeave: true
        ) else {
            return operativeLevel ? .unavailable : .all
        }
        if plan.readsEveryLeave { return .all }
        return plan.ownQueries.isEmpty ? .nothing : .own(plan.ownQueries)
    }
}

/// The job kind a job belongs to (`WorkCatalogue`): the collection it is stored in.
nonisolated enum JobKind: String, Sendable, Codable {
    case projects
    case smallWorks
}

extension Project {
    /// `projects` or `smallWorks` (`JobKind`), as `canSeeJob` / `canEditJob` take it: the collection the document
    /// was read from (`sourceCollection`), never a guess from `jobType` (RULEBOOK §17 `jobKind`).
    var jobKind: JobKind { sourceCollection }

    /// The stored manager fields of this job (`JobManagerFields`): `managerIds` and `managerId` in their stored
    /// spelling, and the stored `managerUserIds`.
    var jobAccessFields: [String: Any] {
        var fields: [String: Any] = [
            "managerIds": managerIds.map { storedManagerId(for: $0) },
            "managerUserIds": storedManagerUserIds,
        ]
        if let managerId { fields["managerId"] = storedManagerId(for: managerId) }
        return fields
    }
}

// MARK: - Script calls

extension CanonicalBusinessEngine {
    /// `JOB_MANAGER_LIST_FIELDS`: the job fields that make up its manager list.
    nonisolated static var jobManagerListFields: [String] {
        constant("JOB_MANAGER_LIST_FIELDS", as: [String].self) ?? ["managerIds", "managerId", "assignedManagerUserIds", "managerUserIds"]
    }

    /// `seesEveryJob(role, kind, toggles)`: 1.33.0 admins and every manager outside operative mode, whatever the toggles.
    nonisolated static func seesEveryJob(_ viewer: JobAccessViewer, kind: JobKind?) -> Bool {
        let json = viewer.json
        return callJSON("seesEveryJob", arguments: [json["role"] as Any, kind?.rawValue ?? NSNull(), json["toggles"] as Any]) as? Bool ?? false
    }

    /// `canSeeJob(viewer, job, managers, kind)`. False when the script did not answer.
    nonisolated static func canSeeJob(_ viewer: JobAccessViewer, job: [String: Any], managers: [[String: Any]], kind: JobKind) -> Bool {
        callJSON("canSeeJob", arguments: [viewer.json, job, managers, kind.rawValue]) as? Bool ?? false
    }

    /// `canCreateJob(viewer, kind)`: Add Project / Add Small Works.
    nonisolated static func canCreateJob(_ viewer: JobAccessViewer, kind: JobKind) -> Bool {
        callJSON("canCreateJob", arguments: [viewer.json, kind.rawValue]) as? Bool ?? false
    }

    /// `canChangeJobManagers(viewer, kind)`: the manager picker on a job.
    nonisolated static func canChangeJobManagers(_ viewer: JobAccessViewer, kind: JobKind) -> Bool {
        callJSON("canChangeJobManagers", arguments: [viewer.json, kind.rawValue]) as? Bool ?? false
    }

    /// `canEditJob(viewer, job, kind, managers)`: Edit on a job.
    nonisolated static func canEditJob(_ viewer: JobAccessViewer, job: [String: Any], kind: JobKind, managers: [[String: Any]]) -> Bool {
        callJSON("canEditJob", arguments: [viewer.json, job, kind.rawValue, managers]) as? Bool ?? false
    }

    /// `canWriteBooking(viewer, booking, job, managers)`: create, edit or cancel a labour, manager site or
    /// subcontractor booking. `booking` is `{ collection, projectId?, userId?, locationType?, locationId? }`;
    /// `job` the stored job the booking names (nil when missing → admins only).
    nonisolated static func canWriteBooking(_ viewer: JobAccessViewer, booking: [String: Any], job: [String: Any]?, managers: [[String: Any]]) -> Bool {
        canWriteBookingAnswer(viewer, booking: booking, job: job, managers: managers) ?? false
    }

    /// `canWriteBooking`, or nil when the script did not answer (so a caller can tell "no" from "no answer").
    nonisolated static func canWriteBookingAnswer(_ viewer: JobAccessViewer, booking: [String: Any], job: [String: Any]?, managers: [[String: Any]]) -> Bool? {
        callJSON("canWriteBooking", arguments: [viewer.json, booking, job ?? NSNull(), managers]) as? Bool
    }

    /// `canDeleteBooking(viewer, booking, job, managers)`.
    nonisolated static func canDeleteBooking(_ viewer: JobAccessViewer, booking: [String: Any], job: [String: Any]?, managers: [[String: Any]]) -> Bool {
        callJSON("canDeleteBooking", arguments: [viewer.json, booking, job ?? NSNull(), managers]) as? Bool ?? false
    }

    /// `jobManagerUserIds(job, managers, accounts)`: `managerUserIds` to write beside `managerIds`. Nil when the
    /// script did not answer.
    nonisolated static func jobManagerUserIds(job: [String: Any], managers: [[String: Any]], accounts: [[String: Any]]) -> [String]? {
        callJSON("jobManagerUserIds", arguments: [job, managers, accounts]) as? [String]
    }

    /// `jobWriteWithoutManagerList(fields)` over the keys: the keys left once `JOB_MANAGER_LIST_FIELDS` are removed.
    nonisolated static func jobWriteKeysWithoutManagerList(_ keys: [String]) -> Set<String>? {
        var probe: [String: Any] = [:]
        for key in keys { probe[key] = true }
        guard let kept = callJSON("jobWriteWithoutManagerList", arguments: [probe]) as? [String: Any] else { return nil }
        return Set(kept.keys)
    }

    /// `jobQueryPlan(viewer, { documentIds, enforced })`. Nil when the script did not answer. `enforced` nil uses the
    /// rulebook's `ENFORCED_READS_ACTIVE` (1.10.1: off until the backfill); tests pass true to check enforced plans.
    nonisolated static func jobQueryPlan(_ viewer: JobAccessViewer, documentIds: [String], enforced: Bool? = nil) -> [String: Any]? {
        var options: [String: Any] = ["documentIds": documentIds]
        if let enforced { options["enforced"] = enforced }
        return callJSON("jobQueryPlan", arguments: [viewer.json, options]) as? [String: Any]
    }

    /// `bookingQueryPlan(viewer, visibleJobIds, { ownBookingIds, ownManagerBookingIds })`. Nil when the script did not
    /// answer. RULEBOOK 1.183.0 §17: with `ownManagerBookingIds`, an empty list too, somebody who reads only their own
    /// bookings also asks for the days booked while they were a manager (`managerSiteBookings`, `userId in`).
    nonisolated static func bookingQueryPlan(
        _ viewer: JobAccessViewer,
        visibleJobIds: [String],
        ownBookingIds: [String]?,
        ownManagerBookingIds: [String]? = nil,
        enforced: Bool? = nil
    ) -> [String: Any]? {
        var options: [String: Any] = ownBookingIds.map { ["ownBookingIds": $0] } ?? [:]
        if let ownManagerBookingIds { options["ownManagerBookingIds"] = ownManagerBookingIds }
        if let enforced { options["enforced"] = enforced }
        return callJSON("bookingQueryPlan", arguments: [viewer.json, visibleJobIds, options]) as? [String: Any]
    }

    /// RULEBOOK 1.170.0 §17 `ownReadIdsForAccount(account, operatives, { organizationId, ownReadsOnly })`: the ids the
    /// signed-in person's own booking queries ask for in the open company (`ownBookingIds` of `bookingQueryPlan`). In a
    /// company that is not their home company the security rules refuse the ids they had before, and one refused id
    /// refuses the whole query, so those are left out there. Nil when the script did not answer.
    nonisolated static func ownReadIdsForAccount(
        _ account: CanonicalBookingPersonAccount,
        homeOrganizationId: String?,
        operatives: [CanonicalBookingPersonOperative],
        organizationId: String,
        ownReadsOnly: Bool
    ) -> [String]? {
        let row: [String: Any] = [
            "id": account.id,
            "email": account.email.map { $0 as Any } ?? NSNull(),
            "formerIds": account.formerIds ?? [],
            "aliasIds": account.aliasIds ?? [],
            "homeOrganizationId": homeOrganizationId.map { $0 as Any } ?? NSNull(),
        ]
        let rows: [[String: Any]] = operatives.map { ["id": $0.id, "email": $0.email.map { $0 as Any } ?? NSNull()] }
        let options: [String: Any] = ["organizationId": organizationId, "ownReadsOnly": ownReadsOnly]
        return callJSON("ownReadIdsForAccount", arguments: [row, rows, options]) as? [String]
    }

    /// `readsEveryBooking(viewer)`.
    nonisolated static func readsEveryBooking(_ viewer: JobAccessViewer, enforced: Bool? = nil) -> Bool {
        let options: [String: Any] = enforced.map { ["enforced": $0] } ?? [:]
        return callJSON("readsEveryBooking", arguments: [viewer.json, options]) as? Bool ?? false
    }

    // MARK: Annual leave reads (RULEBOOK 1.56.0 §9, §17, owner answers 17 Nov)

    /// `OWN_LEAVE_IDS_PER_QUERY`: own ids per leave `or` query (6 from 1.73.2: the rules' lookup budget). Nil when the script did not answer.
    nonisolated static var ownLeaveIdsPerQuery: Int? {
        constant("OWN_LEAVE_IDS_PER_QUERY", as: Int.self)
    }

    /// `leaveQueryValues(uid, ownIds, email)` → the ids (uid first, then `ownIds`, exact de-dupe) and the account email
    /// as stored and lower-cased (on `userId` only). Nil when the script did not answer.
    nonisolated static func leaveQueryValues(uid: String, ownIds: [String], email: String?) -> RulebookLeaveQueryValues? {
        guard let row = callJSON("leaveQueryValues", arguments: [uid, ownIds, email.map { $0 as Any } ?? NSNull()]) as? [String: Any],
              let ids = row["ids"] as? [String], let emails = row["emails"] as? [String] else { return nil }
        return RulebookLeaveQueryValues(ids: ids, emails: emails)
    }

    /// `readsOnlyOwnLeave(viewer, { operativeOwnLeave })`: true only with the switch on and the viewer at the operative
    /// level (`role.isOperativeMode` set from `permissionLevelOf`). Nil when the script did not answer.
    nonisolated static func readsOnlyOwnLeave(_ viewer: JobAccessViewer, operativeOwnLeave: Bool) -> Bool? {
        callJSON("readsOnlyOwnLeave", arguments: [viewer.json, ["operativeOwnLeave": operativeOwnLeave]]) as? Bool
    }

    /// `leaveQueryPlan(viewer, { ownIds, email, operativeOwnLeave })` → `{ readsEveryLeave, queries }`. The viewer's
    /// `role.isOperativeMode` must be `permissionLevelOf(user) == operative` (`JobAccessViewer.leaveViewer`). Nil when
    /// the script did not answer.
    nonisolated static func leaveQueryPlan(
        _ viewer: JobAccessViewer?,
        ownIds: [String],
        email: String?,
        operativeOwnLeave: Bool
    ) -> RulebookLeaveQueryPlan? {
        let options: [String: Any] = [
            "ownIds": ownIds,
            "email": email.map { $0 as Any } ?? NSNull(),
            "operativeOwnLeave": operativeOwnLeave,
        ]
        guard let row = callJSON("leaveQueryPlan", arguments: [viewer.map { $0.json as Any } ?? NSNull(), options]) as? [String: Any],
              let queries = row["queries"] as? [[String: Any]] else { return nil }
        var own: [RulebookOwnLeaveQuery] = []
        var readsAll = false
        for query in queries where query["collection"] as? String == "holidayBookings" {
            switch query["kind"] as? String {
            case "all":
                readsAll = true
            case "own":
                let parts = query["anyOf"] as? [[String: Any]] ?? []
                func values(_ field: String) -> [String] {
                    parts.first { $0["field"] as? String == field }?["values"] as? [String] ?? []
                }
                own.append(RulebookOwnLeaveQuery(userIdValues: values("userId"), operativeIdValues: values("operativeId")))
            default:
                continue
            }
        }
        return RulebookLeaveQueryPlan(readsEveryLeave: (row["readsEveryLeave"] as? Bool ?? false) || readsAll, ownQueries: own)
    }

    /// `operativeOwnLeaveEnabled(config, organizationId)` (`OPERATIVE_OWN_LEAVE_SWITCH_FIELD` exactly `true`, or the id
    /// in `OPERATIVE_OWN_LEAVE_ORGANIZATION_IDS_FIELD`). Nil when the script did not answer.
    nonisolated static func operativeOwnLeaveEnabled(config: [String: Any]?, organizationId: String) -> Bool? {
        callJSON("operativeOwnLeaveEnabled", arguments: [config.map { $0 as Any } ?? NSNull(), organizationId]) as? Bool
    }

    /// `OPERATIVE_OWN_LEAVE_SWITCH_FIELD` (`operativeOwnLeave`).
    nonisolated static var operativeOwnLeaveSwitchField: String? {
        constant("OPERATIVE_OWN_LEAVE_SWITCH_FIELD", as: String.self)
    }

    /// `OPERATIVE_OWN_LEAVE_ORGANIZATION_IDS_FIELD` (`operativeOwnLeaveOrganizationIds`).
    nonisolated static var operativeOwnLeaveOrganizationIdsField: String? {
        constant("OPERATIVE_OWN_LEAVE_ORGANIZATION_IDS_FIELD", as: String.self)
    }

    /// `warningScopeFor({ viewer, visibleJobIds, bookings, managerBookings, people, operatives })`. `{ kind: 'all' }`
    /// when the script did not answer (the scan then behaves as before 1.10.0).
    nonisolated static func warningScopeFor(
        viewer: JobAccessViewer,
        visibleJobIds: [String],
        bookings: [[String: Any]],
        managerBookings: [[String: Any]],
        people: [[String: Any]],
        operatives: [[String: Any]],
        jobs: [[String: Any]] = [],
        managers: [[String: Any]] = [],
        roster: [[String: Any]] = [],
        enforced: Bool? = nil
    ) -> [String: Any] {
        // RULEBOOK 1.31.0 §5: `jobs` (stored manager fields), `managers` and `roster` (line-manager fields) decide a
        // manager's scope; `visibleJobIds`, `bookings` and `managerBookings` are no longer read by the script.
        var input: [String: Any] = [
            "viewer": viewer.json,
            "visibleJobIds": visibleJobIds,
            "bookings": bookings,
            "managerBookings": managerBookings,
            "people": people,
            "operatives": operatives,
            "jobs": jobs,
            "managers": managers,
            "roster": roster,
        ]
        if let enforced { input["enforced"] = enforced }
        // Fail closed: the script silent is the empty scope (no warnings), never everything.
        return callJSON("warningScopeFor", arguments: [input]) as? [String: Any] ?? noWarningScope
    }

    /// The rulebook's scope for a viewer it cannot place (`warningScopeFor` with no viewer: no job, no person, no
    /// unbooked labour). Used while the signed-in profile is not loaded and when the script does not answer, so a
    /// manager never sees the whole company for a moment (owner decisions 4 Nov / 6 Nov, RULEBOOK §5, §6).
    nonisolated static var noWarningScope: [String: Any] {
        if let none = callJSON("warningScopeFor", arguments: [[String: Any]()]) as? [String: Any] { return none }
        return ["kind": "jobs", "jobIds": [String](), "personIds": [String](), "personEmails": [String](), "unbookedLabour": false]
    }

    /// RULEBOOK 1.33.0 §6 `dailyOverviewScopeFor({ viewer, roster, people, operatives })`: admins everything
    /// (`{ kind: 'all' }`); a manager only themselves and their reports, with no job part. `{ kind: 'all' }` when the
    /// script did not answer.
    nonisolated static func dailyOverviewScopeFor(
        viewer: JobAccessViewer,
        roster: [[String: Any]],
        people: [[String: Any]],
        operatives: [[String: Any]],
        enforced: Bool? = nil
    ) -> [String: Any] {
        var input: [String: Any] = [
            "viewer": viewer.json,
            "roster": roster,
            "people": people,
            "operatives": operatives,
        ]
        if let enforced { input["enforced"] = enforced }
        // Fail closed (as `warningScopeFor`): the script silent shows nobody, never everyone.
        return callJSON("dailyOverviewScopeFor", arguments: [input]) as? [String: Any] ?? noWarningScope
    }

    /// RULEBOOK 1.33.0 §6 `isDailyOverviewRowInScope(scope, { personIds, email, subcontractor })`: a booked person, a
    /// person on leave, an unbooked person or their hours; a subcontractor booking only for `all`. No scope (nil) keeps
    /// every row; true when the script did not answer.
    nonisolated static func isDailyOverviewRowInScope(
        _ scope: [String: Any]?,
        personIds: [String],
        email: String?,
        subcontractor: Bool = false
    ) -> Bool {
        var row: [String: Any] = ["personIds": personIds, "email": email ?? NSNull()]
        if subcontractor { row["subcontractor"] = true }
        return callJSON("isDailyOverviewRowInScope", arguments: [scope ?? NSNull(), row]) as? Bool ?? true
    }

    /// `isJobInWarningScope(scope, jobId)`.
    nonisolated static func isJobInWarningScope(_ scope: [String: Any], jobId: String) -> Bool {
        callJSON("isJobInWarningScope", arguments: [scope, jobId]) as? Bool ?? true
    }

    /// `isPersonInWarningScope(scope, ids, email)`.
    nonisolated static func isPersonInWarningScope(_ scope: [String: Any], ids: [String], email: String?) -> Bool {
        callJSON("isPersonInWarningScope", arguments: [scope, ids, email ?? NSNull()]) as? Bool ?? true
    }
}

// MARK: - The signed-in viewer, for code that is not handed a store

extension Notification.Name {
    /// The inputs of `jobQueryPlan` / `bookingQueryPlan` changed (viewer, visible jobs, own booking ids or an
    /// operative's job ids): job and booking listeners re-plan their queries (§17).
    static let jobReadPlanDidChange = Notification.Name("jobReadPlanDidChange")
    /// The signed-in viewer (`JobAccessContext.readViewer`) changed: warnings re-scan under the new scope.
    static let jobAccessViewerDidChange = Notification.Name("jobAccessViewerDidChange")
    /// RULEBOOK 1.56.0: an input of `leaveQueryPlan` that `jobReadPlanDidChange` does not cover changed — the
    /// `operativeOwnLeave` switch for the open organisation, or the signed-in person's level or stored email. The
    /// annual-leave listener re-plans (`HolidayStore`).
    static let leaveReadPlanDidChange = Notification.Name("leaveReadPlanDidChange")
}

/// The signed-in account as the read plans see it (the real profile, never role testing: the security rules read the
/// real one), the managers list and accounts `jobManagerUserIds` resolves against, and the ids the plans take.
/// Updated by `UserStore`, `OperativeStore`, `ProjectStore` and `BookingStore`. App plumbing, not a rule.
nonisolated enum JobAccessContext {
    nonisolated(unsafe) private(set) static var readViewer: JobAccessViewer?
    /// `JobManagerRosterRow { id, email }` for `organizations/{orgId}/managers`.
    nonisolated(unsafe) private(set) static var managers: [[String: Any]] = []
    /// `JobManagerAccount { id, email, isActive }` for the roster.
    nonisolated(unsafe) private(set) static var accounts: [[String: Any]] = []
    /// The viewer's `bookingIdsForAccount` (stored spellings).
    nonisolated(unsafe) private(set) static var ownBookingIds: [String] = []
    /// The stored ids of the jobs this device loaded (a restricted manager's visible jobs).
    nonisolated(unsafe) private(set) static var visibleJobIds: [String] = []
    /// The job ids named by an operative's own bookings (single-document job reads while `enforcedReads` is off).
    nonisolated(unsafe) private(set) static var operativeJobIds: [String] = []
    /// The job ids an operative reads one by one with `enforcedReads` on: `operativeJobIds`, the jobs of their tasks and
    /// deadlines and those of job-linked manager site bookings (`refreshOperativeJobIds`).
    nonisolated(unsafe) private(set) static var enforcedOperativeJobIds: [String] = []
    /// What `enforcedOperativeJobIds` adds, each as last loaded for the open organisation.
    nonisolated(unsafe) private static var managerSiteJobIds: [String] = []
    /// `managerSiteJobIds` for somebody who does not read every booking: an operative's own days as a manager.
    nonisolated(unsafe) private static var ownDayJobIds: [String] = []
    nonisolated(unsafe) private static var loadedTasks: [ProjectTask] = []
    nonisolated(unsafe) private static var deadlineJobIds: [String] = []

    private static func post() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .jobReadPlanDidChange, object: nil)
        }
    }

    private static func sortedUnique(_ ids: [String]) -> [String] {
        Array(Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })).sorted()
    }

    /// True while someone is signed in on this device (`FirebaseBackend.currentUser`).
    nonisolated(unsafe) private(set) static var signedIn = false

    static func updateSignedIn(_ value: Bool) {
        signedIn = value
    }

    /// Signed in but the profile has not loaded yet: the warning and Daily Overview scopes are then the empty scope
    /// (`noWarningScope`), never everything. With nobody signed in (unit tests, the signed-out screens) there is no
    /// viewer to wait for and the unscoped rules apply as before.
    static var viewerPending: Bool { signedIn && readViewer == nil }

    /// What a screen shows while `viewerPending`: loading online; offline the profile may never load, so it says so
    /// instead of spinning for ever (review of #242).
    static func viewerPendingMessage(isOnline: Bool) -> String {
        isOnline ? "Loading your team…" : "Your profile hasn't loaded — connect to the internet."
    }

    /// RULEBOOK 1.56.0 §9: whether the signed-in person is at the operative level (`permissionLevelOf`), and their
    /// account email as stored — the inputs `leaveQueryPlan` takes beside `readViewer` and `ownBookingIds`.
    nonisolated(unsafe) private(set) static var leaveOperativeLevel = false
    nonisolated(unsafe) private(set) static var leaveEmail: String?

    static func updateLeaveViewer(operativeLevel: Bool, email: String?) {
        let trimmed = email?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nextEmail = (trimmed?.isEmpty ?? true) ? nil : trimmed
        guard operativeLevel != leaveOperativeLevel || nextEmail != leaveEmail else { return }
        leaveOperativeLevel = operativeLevel
        leaveEmail = nextEmail
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .leaveReadPlanDidChange, object: nil)
        }
    }

    static func updateViewer(_ viewer: JobAccessViewer?) {
        guard viewer != readViewer else { return }
        readViewer = viewer
        post()
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .jobAccessViewerDidChange, object: nil)
        }
    }

    @MainActor static func updateManagers(_ rows: [Manager]) {
        managers = rows.map { ["id": $0.firestoreDocumentId, "email": $0.email] }
        refreshOperativeJobIds()
    }

    @MainActor static func updateAccounts(_ users: [AppUser]) {
        accounts = users.map { ["id": $0.id, "email": $0.email, "isActive": $0.isActive] }
    }

    nonisolated(unsafe) private static var ownAccount: CanonicalBusinessEngine.CanonicalBookingPersonAccount?
    nonisolated(unsafe) private static var operativeRows: [CanonicalBusinessEngine.CanonicalBookingPersonOperative] = []
    /// The company stored on the signed-in person's `users/{uid}`, never the open one.
    nonisolated(unsafe) private static var ownHomeOrganizationId: String?

    /// The ids `bookingQueryPlan` takes for the signed-in person in the open company (`ownReadIdsForAccount`). Nil before
    /// the account is known. Sorted, so the same ids always give the same plan.
    static func bookingReadIds(organizationId: String, enforced: Bool) -> [String]? {
        guard let ownAccount else { return nil }
        return sortedUnique(CanonicalBusinessEngine.ownReadIdsForAccount(
            ownAccount,
            homeOrganizationId: ownHomeOrganizationId,
            operatives: operativeRows,
            organizationId: organizationId,
            ownReadsOnly: enforced
        ) ?? [ownAccount.id])
    }

    /// RULEBOOK 1.183.0 §17: the ids the signed-in person's own manager site bookings are asked for in the open company
    /// (`ownManagerBookingIds` of `bookingQueryPlan`): their account and the ids they had before, `ownReadIdsForAccount`
    /// without the email and the `operatives` rows (web `ownManagerBookingIdsFor`). Never an id only this phone folded
    /// onto them (`sameEmailUserIds`): one id the rules refuse refuses the whole query. Empty before the account is
    /// known, which asks for the account the viewer is signed in with.
    static func managerBookingReadIds(organizationId: String, enforced: Bool) -> [String] {
        guard let ownAccount else { return [] }
        let account = CanonicalBusinessEngine.CanonicalBookingPersonAccount(
            id: ownAccount.id, email: nil, formerIds: ownAccount.formerIds, aliasIds: nil
        )
        return sortedUnique(CanonicalBusinessEngine.ownReadIdsForAccount(
            account,
            homeOrganizationId: ownHomeOrganizationId,
            operatives: [],
            organizationId: organizationId,
            ownReadsOnly: enforced
        ) ?? [ownAccount.id])
    }

    /// The signed-in account, for its own booking ids (`bookingIdsForAccount`, `bookingReadIds`).
    @MainActor static func updateOwnAccount(_ user: AppUser?, homeOrganizationId: String? = nil) {
        let next = user.map {
            CanonicalBusinessEngine.CanonicalBookingPersonAccount(
                id: $0.id, email: $0.email, formerIds: $0.formerUserIds, aliasIds: $0.sameEmailUserIds
            )
        }
        guard next != ownAccount || homeOrganizationId != ownHomeOrganizationId else { return }
        ownAccount = next
        ownHomeOrganizationId = homeOrganizationId
        recomputeOwnBookingIds()
        // `bookingReadIds` can change while the ids above stay the same (another home company). The same plan keeps its
        // listeners.
        post()
    }

    /// The operatives catalogue, for the signed-in account's own booking ids.
    @MainActor static func updateOperatives(_ operatives: [Operative]) {
        let next = operatives.map { CanonicalBusinessEngine.CanonicalBookingPersonOperative(id: $0.documentId, email: $0.email) }
        guard next != operativeRows else { return }
        operativeRows = next
        recomputeOwnBookingIds()
        refreshOperativeJobIds()
    }

    private static func recomputeOwnBookingIds() {
        guard let ownAccount else {
            updateOwnBookingIds([])
            return
        }
        let ids = CanonicalBusinessEngine.bookingIdsForAccount(ownAccount, operatives: operativeRows)
            ?? [ownAccount.id] + (ownAccount.formerIds ?? []) + (ownAccount.aliasIds ?? [])
        updateOwnBookingIds(ids)
    }

    /// Labour bookings on screen. Every labour booking's job, cancelled ones included, as web `replanOperativeJobs`
    /// passes them; the job lists still show only the jobs of bookings that occupy a day. Filtering here first meant
    /// iOS read fewer job documents than web for the same operative.
    @MainActor static func updateOperativeJobIds(bookings: [Booking]) {
        updateOperativeJobIds(bookings.map(\.storedProjectId))
        refreshOperativeJobIds()
    }

    /// Manager site bookings on screen: the job of each one on a project or a small work.
    @MainActor static func updateOperativeJobIds(managerBookings: [ManagerSiteBooking]) {
        managerSiteJobIds = managerBookings
            .filter { $0.locationType == .project || $0.locationType == .smallWork }
            .compactMap(\.storedLocationId)
        refreshOperativeJobIds()
    }

    /// The organisation's tasks (one with no job names nothing to read).
    @MainActor static func updateOperativeJobIds(tasks: [ProjectTask]) {
        loadedTasks = tasks.filter { $0.projectKey != "" }
        refreshOperativeJobIds()
    }

    /// The signed-in person's deadline jobs, as stored (`deadlineAssignedProjectIds`).
    @MainActor static func updateOperativeJobIds(deadlineJobIds ids: [String]) {
        deadlineJobIds = ids
        refreshOperativeJobIds()
    }

    /// The `documentIds` of an operative's `jobQueryPlan`. Owner decision 20 Dec: with `enforcedReads` on they are also the
    /// jobs of their tasks, deadlines and manager site bookings (§17, §21). While it is off, the jobs of their bookings,
    /// and since 1.183.0 those of their own days as a manager, as on the website: those days are on their timesheet and
    /// need the name of the job.
    static func jobDocumentIds(enforced: Bool) -> [String] {
        enforced ? enforcedOperativeJobIds : sortedUnique(operativeJobIds + ownDayJobIds)
    }

    /// Works out `enforcedOperativeJobIds` as web `replanOperativeJobs`: `operativeJobIds(viewer, context)` over tasks and
    /// deadlines, plus manager site bookings. Only ever adds to the jobs of their labour bookings. Staff read whole
    /// collections (`readsEveryBooking`), so nothing is worked out for them.
    @MainActor static func refreshOperativeJobIds() {
        var ids = operativeJobIds
        var ownDays: [String] = []
        if let viewer = readViewer, !CanonicalBusinessEngine.readsEveryBooking(viewer) {
            var context = WorksListContextBuilder.context(
                operatives: [],
                bookings: [],
                managerSiteBookings: [],
                tasks: loadedTasks,
                deadlineJobIds: deadlineJobIds
            )
            context.operatives = operativeRows.map { ["id": $0.id, "email": $0.email ?? ""] }
            ids += CanonicalBusinessEngine.operativeJobIds(viewer: viewer, context: context) + managerSiteJobIds
            ownDays = sortedUnique(managerSiteJobIds)
        }
        let next = sortedUnique(ids)
        let ownDaysChanged = ownDays != ownDayJobIds
        let enforcedChanged = next != enforcedOperativeJobIds
        ownDayJobIds = ownDays
        enforcedOperativeJobIds = next
        // Only the ids the read plan uses now. Switching it on re-plans by itself (`SecuritySwitchContext.update`).
        if SecuritySwitchContext.enforcedReads ? enforcedChanged : ownDaysChanged { post() }
    }

    static func updateOwnBookingIds(_ ids: [String]) {
        let next = sortedUnique(ids)
        guard next != ownBookingIds else { return }
        ownBookingIds = next
        post()
    }

    /// Stored manager fields of each loaded job, by lower-cased document id (the job a booking names).
    nonisolated(unsafe) private(set) static var jobFieldsById: [String: [String: Any]] = [:]

    /// Every loaded job as `{ id, ...stored manager fields }` (RULEBOOK 1.31.0 `warningScopeFor` `jobs`).
    nonisolated static var jobManagerRows: [[String: Any]] {
        jobFieldsById.map { key, fields in
            var row = fields
            row["id"] = key
            return row
        }
    }

    /// The jobs this device loaded: their ids for `bookingQueryPlan` and their manager fields for `canWriteBooking`.
    @MainActor static func updateJobs(_ projects: [Project]) {
        var fields: [String: [String: Any]] = [:]
        var labels: [String: String] = [:]
        for job in projects {
            fields[job.documentId.lowercased()] = job.jobAccessFields
            // RULEBOOK 1.86.0 "Not synced": the job's label on a summary row (display only).
            let label = [job.jobNumber, job.siteName]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            labels[job.documentId.lowercased()] = label.isEmpty ? "Job" : label
        }
        jobFieldsById = fields
        OfflineSyncSummary.jobLabelsById = labels
        updateVisibleJobIds(projects.map(\.documentId))
        BookingJobCollectionContext.update(projects)
    }

    /// The refusal message when the signed-in account may not create, edit, cancel or delete this booking
    /// (`canWriteBooking` / `canDeleteBooking`, RULEBOOK 1.10.0 §2, §16), else nil. Nil too before the profile loads
    /// (the security rules still decide).
    static func bookingWriteRefusal(
        collection: String,
        projectId: String? = nil,
        userId: String? = nil,
        locationType: String? = nil,
        locationId: String? = nil,
        isDelete: Bool = false
    ) -> String? {
        guard let viewer = readViewer else { return nil }
        var booking: [String: Any] = ["collection": collection]
        if let projectId { booking["projectId"] = projectId }
        if let userId { booking["userId"] = userId }
        if let locationType { booking["locationType"] = locationType }
        if let locationId { booking["locationId"] = locationId }
        let jobKey = (collection == "managerSiteBookings" ? locationId : projectId)?.lowercased() ?? ""
        let job = jobKey.isEmpty ? nil : jobFieldsById[jobKey]
        let allowed = isDelete
            ? CanonicalBusinessEngine.canDeleteBooking(viewer, booking: booking, job: job, managers: managers)
            : CanonicalBusinessEngine.canWriteBooking(viewer, booking: booking, job: job, managers: managers)
        if allowed { return nil }
        if viewer.role.isOperativeMode || !(viewer.role.isManager || viewer.role.isAdmin || viewer.role.isSuperAdmin) {
            return "Only admins and the job's managers can change bookings."
        }
        return "You can only change bookings on jobs you manage."
    }

    /// RULEBOOK 1.96.0 §8 `viewerCanRebook` for the timesheet review ✕ confirm: `canWriteBooking` for this booking
    /// (admins; a manager on a job they manage, or their own non-job booking). Nil before the profile loads or when
    /// the script did not answer, so the rulebook shows no note on a guess.
    static func viewerCanRebook(
        collection: String,
        projectId: String? = nil,
        userId: String? = nil,
        locationType: String? = nil,
        locationId: String? = nil
    ) -> Bool? {
        guard let viewer = readViewer else { return nil }
        var booking: [String: Any] = ["collection": collection]
        if let projectId { booking["projectId"] = projectId }
        if let userId { booking["userId"] = userId }
        if let locationType { booking["locationType"] = locationType }
        if let locationId { booking["locationId"] = locationId }
        let jobKey = (collection == "managerSiteBookings" ? locationId : projectId)?.lowercased() ?? ""
        let job = jobKey.isEmpty ? nil : jobFieldsById[jobKey]
        return CanonicalBusinessEngine.canWriteBookingAnswer(viewer, booking: booking, job: job, managers: managers)
    }

    /// RULEBOOK 1.33.0 §2 `bookingRemoveAction(viewer, booking, job, managers)`: the one remove control a booking
    /// screen shows — `delete` (with its tombstone) for exactly the people `canDeleteBooking` allows, `none` for
    /// everyone else; there is no cancel. `delete` before the profile loads (the security rules still decide).
    static func bookingRemoveAction(
        collection: String,
        projectId: String? = nil,
        userId: String? = nil,
        locationType: String? = nil,
        locationId: String? = nil
    ) -> String {
        guard let viewer = readViewer else { return "delete" }
        var booking: [String: Any] = ["collection": collection]
        if let projectId { booking["projectId"] = projectId }
        if let userId { booking["userId"] = userId }
        if let locationType { booking["locationType"] = locationType }
        if let locationId { booking["locationId"] = locationId }
        let jobKey = (collection == "managerSiteBookings" ? locationId : projectId)?.lowercased() ?? ""
        let job = jobKey.isEmpty ? nil : jobFieldsById[jobKey]
        return CanonicalBusinessEngine.bookingRemoveAction(viewer, booking: booking, job: job, managers: managers)
    }

    static func updateVisibleJobIds(_ ids: [String]) {
        let next = sortedUnique(ids)
        guard next != visibleJobIds else { return }
        visibleJobIds = next
        post()
    }

    static func updateOperativeJobIds(_ ids: [String]) {
        let next = sortedUnique(ids)
        guard next != operativeJobIds else { return }
        operativeJobIds = next
        post()
    }

    /// Re-derives the read viewer and the leave viewer from the signed-in profile the app holds now (set by
    /// `UserStore`; `refreshJobAccessViewer`). Called right after the viewer is cleared on an organisation switch.
    nonisolated(unsafe) static var viewerRederiver: (@MainActor () -> Void)?

    /// Organisation switch and sign-out: another company's job ids and managers never plan this one's reads.
    /// RULEBOOK 1.56.0 (review of #246, 2nd round): the viewer and the leave viewer are cleared (posting the same
    /// notifications `updateViewer` / `updateLeaveViewer` post, so every consumer re-plans) and then re-derived at
    /// once from the profile `UserStore` holds — when the new company's profile loaded before the switch, nothing
    /// else would set them again and screens would stay on "Loading your team…".
    @MainActor static func resetForOrganizationSwitchAndRederiveViewer() {
        resetForOrganizationSwitch()
        updateLeaveViewer(operativeLevel: false, email: nil)
        updateViewer(nil)
        viewerRederiver?()
    }

    /// The reads that belong to one organisation (job ids, managers, accounts, own booking ids). The viewer is kept;
    /// `resetForOrganizationSwitchAndRederiveViewer` clears and re-derives it.
    static func resetForOrganizationSwitch() {
        operativeRows = []
        jobFieldsById = [:]
        BookingJobCollectionContext.reset()
        managers = []
        accounts = []
        ownBookingIds = []
        visibleJobIds = []
        operativeJobIds = []
        enforcedOperativeJobIds = []
        managerSiteJobIds = []
        ownDayJobIds = []
        loadedTasks = []
        deadlineJobIds = []
    }

    /// `jobManagerUserIds(job, managers, accounts)` against the loaded managers list and roster. Nil when the
    /// script did not answer or neither list is loaded (the save then leaves the stored list alone).
    @MainActor static func managerUserIds(for job: Project) -> [String]? {
        guard !accounts.isEmpty else { return nil }
        return CanonicalBusinessEngine.jobManagerUserIds(job: job.jobAccessFields, managers: managers, accounts: accounts)
    }
}

extension UserStore {
    /// The viewer for `user` (`personIdSet` ids against the roster, the Projects / Small works toggles).
    func jobAccessViewer(for user: AppUser) -> JobAccessViewer {
        let authUid = Auth.auth().currentUser?.uid.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // 1.33.1 (owner report: Projects took ~20 s): screens read the viewer many times per render, and each read ran
        // `personIdSet` over the whole roster in the script. The answer is kept until the person, the roster or the
        // signed-in account changes (unchanged arrays compare in O(1)).
        let key = JobAccessViewerMemo.Key(user: user, roster: organizationUsers, authUid: authUid, currentUserId: currentUser?.id)
        if let hit = JobAccessViewerMemo.shared.value(for: key) { return hit }
        let viewer = buildJobAccessViewer(for: user, authUid: authUid)
        JobAccessViewerMemo.shared.store(viewer, for: key)
        return viewer
    }

    private func buildJobAccessViewer(for user: AppUser, authUid: String) -> JobAccessViewer {
        let ids = RulebookPeople.ownerIds(for: user, users: organizationUsers)
        return JobAccessViewer(
            role: Self.staffAccountRole(for: user),
            projectsToggle: user.permissions.projects,
            smallWorksToggle: user.permissions.smallWorks,
            uid: user.id == currentUser?.id && !authUid.isEmpty ? authUid : user.id,
            ids: ids,
            email: user.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        )
    }

    /// The viewer the screens gate on (respects role testing). Nil before the profile loads.
    var displayJobAccessViewer: JobAccessViewer? {
        displayUser.map { jobAccessViewer(for: $0) }
    }

    /// Recomputes the read viewer from the real profile (never role testing) and the roster accounts.
    func refreshJobAccessContext() {
        JobAccessContext.updateAccounts(organizationUsers)
        JobAccessContext.updateOwnAccount(
            currentUser,
            homeOrganizationId: currentUser?.storedOrganizationId ?? firebaseBackend?.sharedUserOrganizationId
        )
        // Review of #242: the launch placeholder (`isProvisional`, an admin-shaped stand-in while `users/{uid}` loads)
        // is never a viewer: its admin flags would show a manager the whole company. Until the real profile loads the
        // viewer is pending (warnings and Daily Overview show nobody; the read plans read as before the profile).
        refreshJobAccessViewer()
    }

    /// The read viewer and the leave viewer from the real profile only (never the accounts, managers or job ids,
    /// which belong to the organisation the roster was loaded for). Also run right after an organisation switch
    /// clears them (`JobAccessContext.viewerRederiver`).
    func refreshJobAccessViewer() {
        let readUser = currentUser.flatMap { $0.isProvisional ? nil : $0 }
        // RULEBOOK 1.56.0 §9 (owner answer 17 Nov Q2): only the operative level (`permissionLevelOf`) is narrowed.
        JobAccessContext.updateLeaveViewer(operativeLevel: readUser?.permissionLevel == .operative, email: readUser?.email)
        JobAccessContext.updateViewer(currentUser.flatMap { $0.isProvisional ? nil : jobAccessViewer(for: $0) })
        JobAccessContext.refreshOperativeJobIds()
        SiteAuditVisibility.signedInPerson = readUser
    }

    // MARK: Gates the screens call

    /// `canCreateJob`: Add Project (`.projects`) / Add Small Works (`.smallWorks`).
    func canCreateJob(kind: JobKind) -> Bool {
        guard let viewer = displayJobAccessViewer else { return false }
        return CanonicalBusinessEngine.canCreateJob(viewer, kind: kind)
    }

    /// `canEditJob`: Edit on this job.
    func canEditJob(_ job: Project) -> Bool {
        guard let viewer = displayJobAccessViewer else { return false }
        return CanonicalBusinessEngine.canEditJob(viewer, job: job.jobAccessFields, kind: job.jobKind, managers: JobAccessContext.managers)
    }

    /// RULEBOOK 1.52.0 §22 `canRenumberVariations(role, { managesJob })` with `isJobManager`: who drags variations into
    /// a new order in the VO tracker (admins and this job's managers; owner decision 23 Nov: the iPhone reorders too).
    func canRenumberVariations(on job: Project) -> Bool {
        guard let viewer = displayJobAccessViewer else { return false }
        let managesJob = CanonicalBusinessEngine.isJobManager(viewer, job: job.jobAccessFields, managers: JobAccessContext.managers)
        return CanonicalBusinessEngine.canRenumberVariations(viewer.role, managesJob: managesJob)
    }

    /// RULEBOOK 1.107.0 §22: the role and job-manager flag `variationNumberChangeChoice` reads — the same inputs
    /// `canRenumberVariations(on:)` passes. Nil without a signed-in viewer.
    func variationRenumberAuthority(on job: Project) -> (role: CanonicalBusinessEngine.CanonicalStaffAccountRole, managesJob: Bool)? {
        guard let viewer = displayJobAccessViewer else { return nil }
        let managesJob = CanonicalBusinessEngine.isJobManager(viewer, job: job.jobAccessFields, managers: JobAccessContext.managers)
        return (viewer.role, managesJob)
    }

    /// `canChangeJobManagers`: the manager picker on a job of this kind.
    func canChangeJobManagers(kind: JobKind) -> Bool {
        guard let viewer = displayJobAccessViewer else { return false }
        return CanonicalBusinessEngine.canChangeJobManagers(viewer, kind: kind)
    }

    /// `canSeeJob` for one job.
    func canSeeJob(_ job: Project) -> Bool {
        guard let viewer = displayJobAccessViewer else { return false }
        return CanonicalBusinessEngine.canSeeJob(viewer, job: job.jobAccessFields, managers: JobAccessContext.managers, kind: job.jobKind)
    }

    /// `canWriteBooking` for a labour (`bookings`) or subcontractor (`subcontractorBookings`) booking on `job`.
    func canWriteBooking(collection: String = "bookings", on job: Project?) -> Bool {
        bookingWriteAnswer(collection: collection, on: job) ?? false
    }

    /// `canWriteBooking(collection:on:)`; nil when the profile is not loaded or the script did not answer.
    func bookingWriteAnswer(collection: String = "bookings", on job: Project?) -> Bool? {
        guard let viewer = displayJobAccessViewer else { return nil }
        return Self.bookingWriteAnswer(viewer: viewer, collection: collection, on: job, managers: JobAccessContext.managers)
    }

    static func bookingWriteAnswer(viewer: JobAccessViewer, collection: String, on job: Project?, managers: [[String: Any]]) -> Bool? {
        var booking: [String: Any] = ["collection": collection]
        if let job { booking["projectId"] = job.documentId }
        return CanonicalBusinessEngine.canWriteBookingAnswer(viewer, booking: booking, job: job?.jobAccessFields, managers: managers)
    }

    /// `canDeleteBooking` for a labour or subcontractor booking on `job`.
    func canDeleteBooking(collection: String = "bookings", on job: Project?) -> Bool {
        guard let viewer = displayJobAccessViewer else { return false }
        var booking: [String: Any] = ["collection": collection]
        if let job { booking["projectId"] = job.documentId }
        return CanonicalBusinessEngine.canDeleteBooking(viewer, booking: booking, job: job?.jobAccessFields, managers: JobAccessContext.managers)
    }

    /// `canWriteBooking` for a manager site booking of `userId` at a job (`job`, project or small works) or at a
    /// place with no job (office, working from home, site survey, custom: `job` nil, `locationType` that place).
    func canWriteManagerSiteBooking(userId: String, locationType: String, job: Project?) -> Bool {
        managerSiteBookingWriteAnswer(userId: userId, locationType: locationType, job: job) ?? false
    }

    /// `canWriteManagerSiteBooking`; nil when the profile is not loaded or the script did not answer.
    func managerSiteBookingWriteAnswer(userId: String, locationType: String, job: Project?) -> Bool? {
        guard let viewer = displayJobAccessViewer else { return nil }
        return Self.managerSiteBookingWriteAnswer(viewer: viewer, userId: userId, locationType: locationType, job: job, managers: JobAccessContext.managers)
    }

    static func managerSiteBookingWriteAnswer(
        viewer: JobAccessViewer, userId: String, locationType: String, job: Project?, managers: [[String: Any]]
    ) -> Bool? {
        var booking: [String: Any] = ["collection": "managerSiteBookings", "userId": userId, "locationType": locationType]
        if let job { booking["locationId"] = job.documentId }
        return CanonicalBusinessEngine.canWriteBookingAnswer(viewer, booking: booking, job: job?.jobAccessFields, managers: managers)
    }
}

// MARK: - Daily Overview and warning scope (§17)

/// `warningScopeFor({ viewer, visibleJobIds, bookings, managerBookings, people, operatives })` for the signed-in
/// account (the real profile, as the reads are). Nil when the scope is everything (`{ kind: 'all' }`) or nobody is
/// signed in, so callers keep their unscoped call; the empty scope (`noWarningScope`) while a signed-in person's profile
/// is not loaded (`JobAccessContext.viewerPending`).
@MainActor
enum WarningScopeSupport {
    static func scope(
        bookings: [Booking],
        managerBookings: [ManagerSiteBooking],
        users: [AppUser],
        operatives: [Operative]
    ) -> [String: Any]? {
        // Signed in, profile not loaded yet: nothing, never everything (a manager would otherwise see the whole company).
        if JobAccessContext.viewerPending { return CanonicalBusinessEngine.noWarningScope }
        guard let viewer = JobAccessContext.readViewer else { return nil }
        // RULEBOOK 1.31.0 §5 (owner decision): admins see everything; a manager — whatever their Projects / Small works
        // toggles — themselves, their reports and the jobs they manage. Admins skip building the inputs.
        if (viewer.role.isAdmin || viewer.role.isSuperAdmin) && !viewer.role.isOperativeMode { return nil }
        let scope = CanonicalBusinessEngine.warningScopeFor(
            viewer: viewer,
            visibleJobIds: JobAccessContext.visibleJobIds,
            bookings: bookings.map { ["projectId": $0.storedProjectId, "operativeId": $0.storedOperativeId] },
            managerBookings: managerBookings.map { booking -> [String: Any] in
                var row: [String: Any] = ["userId": booking.userId, "locationType": booking.locationType.rawValue]
                if let key = booking.locationKey ?? booking.locationId.map({ WorkDocumentKeys.storedId(for: $0) }) { row["locationId"] = key }
                return row
            },
            people: users.map { ["id": $0.id, "email": $0.email, "formerIds": $0.formerUserIds + $0.sameEmailUserIds] },
            operatives: operatives.map { ["id": $0.documentId, "email": $0.email] },
            jobs: JobAccessContext.jobManagerRows,
            managers: JobAccessContext.managers,
            roster: RulebookPeople.roster(users),
            // RULEBOOK 1.26.0 §17: with `enforcedReads` on a restricted viewer does not read every booking.
            enforced: SecuritySwitchContext.enforcedReads
        )
        return (scope["kind"] as? String) == "all" ? nil : scope
    }

    /// The scope as JSON for `WarningsComputationInput.warningScopeJSON`.
    static func scopeJSON(
        bookings: [Booking],
        managerBookings: [ManagerSiteBooking],
        users: [AppUser],
        operatives: [Operative]
    ) -> Data? {
        scope(bookings: bookings, managerBookings: managerBookings, users: users, operatives: operatives)
            .flatMap { try? JSONSerialization.data(withJSONObject: $0) }
    }
}

/// RULEBOOK 1.33.0 §6 (owner decision 5 Nov, Q-D1 6 Nov): Daily Overview and the Home on-site / on-leave figures cover
/// the viewer's `dailyOverviewScopeFor` — admins everyone and every subcontractor booking; a manager only themselves
/// and their reports. The inputs are the ones `WarningScopeSupport` passes (web `orgDailyOverviewScope` uses the same
/// roster rows as `orgWarningScope`). The answer is kept per input (roster, operatives, viewer) and each row's answer
/// per scope, so a screen can ask for every row on every render. Nil scope means everything. No rule is decided here.
@MainActor
enum DailyOverviewScopeSupport {
    private static var cached: (key: Int, scope: [String: Any]?)?
    private static var rowAnswers: [String: Bool] = [:]

    /// The signed-in viewer's scope; nil when it is everything (`{ kind: 'all' }`); the empty scope while the profile is
    /// not loaded.
    static func scope(users: [AppUser], operatives: [Operative]) -> [String: Any]? {
        // Signed in, profile not loaded yet: nobody, never everyone. Not cached, and the row answers of an earlier scope
        // are dropped so none of them is reused for this one.
        if JobAccessContext.viewerPending {
            cached = nil
            rowAnswers.removeAll(keepingCapacity: true)
            return CanonicalBusinessEngine.noWarningScope
        }
        guard let viewer = JobAccessContext.readViewer else { return nil }
        var hasher = Hasher()
        hasher.combine(viewer.uid)
        hasher.combine(viewer.ids)
        hasher.combine(viewer.email)
        hasher.combine(viewer.role.isSuperAdmin)
        hasher.combine(viewer.role.isAdmin)
        hasher.combine(viewer.role.isManager)
        hasher.combine(viewer.role.isOperativeMode)
        hasher.combine(users)
        for operative in operatives {
            hasher.combine(operative.documentId)
            hasher.combine(operative.email)
        }
        let key = hasher.finalize()
        if let cached, cached.key == key { return cached.scope }
        let scope = CanonicalBusinessEngine.dailyOverviewScopeFor(
            viewer: viewer,
            roster: RulebookPeople.roster(users),
            people: users.map { ["id": $0.id, "email": $0.email, "formerIds": $0.formerUserIds + $0.sameEmailUserIds] },
            operatives: operatives.map { ["id": $0.documentId, "email": $0.email] },
            enforced: SecuritySwitchContext.enforcedReads
        )
        let result = (scope["kind"] as? String) == "all" ? nil : scope
        cached = (key, result)
        rowAnswers.removeAll(keepingCapacity: true)
        return result
    }

    /// The scope as JSON (for work that leaves the main actor). Nil is everything.
    static func scopeJSON(users: [AppUser], operatives: [Operative]) -> Data? {
        scope(users: users, operatives: operatives).flatMap { try? JSONSerialization.data(withJSONObject: $0) }
    }

    /// `isDailyOverviewRowInScope(scope, row)`, remembered per scope and row.
    static func isRowInScope(_ scope: [String: Any]?, personIds: [String], email: String?, subcontractor: Bool = false) -> Bool {
        guard let scope else { return true }
        let rowKey = personIds.joined(separator: "\u{1F}") + "|" + (email ?? "") + "|" + (subcontractor ? "s" : "p")
        if let hit = rowAnswers[rowKey] { return hit }
        let answer = CanonicalBusinessEngine.isDailyOverviewRowInScope(
            scope, personIds: personIds, email: email, subcontractor: subcontractor
        )
        if rowAnswers.count > 4096 { rowAnswers.removeAll(keepingCapacity: true) }
        rowAnswers[rowKey] = answer
        return answer
    }
}

/// The last few `jobAccessViewer(for:)` answers, by their inputs (main actor only).
@MainActor
final class JobAccessViewerMemo {
    struct Key: Equatable {
        let user: AppUser
        let roster: [AppUser]
        let authUid: String
        let currentUserId: String?
    }

    static let shared = JobAccessViewerMemo()
    private var entries: [(key: Key, viewer: JobAccessViewer)] = []
    private let limit = 4

    func value(for key: Key) -> JobAccessViewer? {
        entries.first { $0.key == key }?.viewer
    }

    func store(_ viewer: JobAccessViewer, for key: Key) {
        entries.removeAll { $0.key == key }
        entries.insert((key, viewer), at: 0)
        if entries.count > limit { entries.removeLast(entries.count - limit) }
    }
}
