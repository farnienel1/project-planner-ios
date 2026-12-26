//
//  Rulebook+WorksCards.swift
//  Project Planner
//
//  RULEBOOK 1.122.0 §21 job list cards (web `lib/canonical/worksCards.ts`, P19 Part B): what a Projects or Small works
//  card, a Clients job row and the job workspace header show — the progress ring (`worksCardProgress`), the days chip
//  (`worksCardDeadline`), the type chip and its colour (`jobTypeDisplay`), the manager line (`jobManagerDisplayName`) —
//  and what the list search keeps (`worksListSearch`). Every answer comes from the packed script; Swift only builds the
//  plain-data inputs (the job as `parseJobDocument` returned it, the managers list and the open organisation's users
//  documents) and maps the answer to the screen. Before 1.122.0 iOS worked each of these out itself
//  (`WorksListProgress`, `WorksDashboardDeadline`, `WorksDashboardJobTypeStyle`, the cards' `managerDisplayName`,
//  `searchFilteredProjects` / `searchFilteredSmallWorks`); those are deleted.
//

import Foundation

extension Project {
    /// This job as the §21 card functions read it: the `worksListJSON` row (id, collection, `isLive`, organisation-zone
    /// start and end day, stored manager ids) plus the stored `jobType` string and `customJobType` (never the decoded
    /// `JobType`, which reads an unknown word as CAT A), `managerName`, and the search fields.
    func worksCardJSON(index: Int = 0) -> [String: Any] {
        var row = worksListJSON(index: index)
        row["jobType"] = storedJobType ?? jobType.rawValue
        row["customJobType"] = customJobType ?? NSNull()
        row["managerName"] = managerName ?? NSNull()
        for (key, value) in worksSearchFields { row[key] = value }
        return row
    }

    /// The fields `worksListSearch` reads, as `parseJobDocument` returns them: job number, site name, address lines,
    /// the stored one-line `siteAddress` (never map-pin coordinates) and `client.name` ('' when none is stored).
    var worksSearchFields: [String: Any] {
        [
            "jobNumber": jobNumber,
            "siteName": siteName,
            "addressLine1": addressLine1,
            "addressLine2": addressLine2 ?? "",
            "townCity": townCity,
            "postcode": postcode,
            "siteAddress": storedSiteAddress ?? "",
            "client": ["name": storedClientName ?? client.name],
        ]
    }

    /// The manager fields `jobManagerDisplayName` reads: `managerId` / `managerIds` in stored spelling and `managerName`.
    var worksCardManagerJSON: [String: Any] {
        var row = jobAccessFields
        row.removeValue(forKey: "managerUserIds")
        row["managerName"] = managerName ?? NSNull()
        return row
    }
}

/// `worksCardDeadline` → `{ kind, days, label, tone }`. `label` '' (kind `none`) shows no chip.
nonisolated struct RulebookWorksCardDeadline: Equatable, Sendable {
    /// `overdue` is never returned (owner decision 8 Dec, P19 Q2); kept so a switch over the kinds stays complete.
    enum Kind: String, Sendable { case completed, inactive, remaining, overdue, none }
    /// `ok` more than 14 days left; `soon` 14 or fewer; `over` overdue; `done` completed, inactive or none.
    enum Tone: String, Sendable { case ok, soon, over, done }

    var kind: Kind
    var days: Int
    var label: String
    var tone: Tone

    init?(_ raw: Any?) {
        guard let row = raw as? [String: Any], let kind = Kind(rawValue: row["kind"] as? String ?? "") else { return nil }
        self.kind = kind
        days = (row["days"] as? NSNumber)?.intValue ?? 0
        label = row["label"] as? String ?? ""
        tone = Tone(rawValue: row["tone"] as? String ?? "") ?? .done
    }
}

/// `jobTypeDisplay` → `{ label, swatch }`. `label` keeps its case ('' when the job has no type); `swatch` is a name of
/// the iOS palette (`proj`, `blue`, `teal`, `amber`, `violet`, `sw`, `slate`).
nonisolated struct RulebookJobTypeDisplay: Equatable, Sendable {
    enum Swatch: String, Sendable { case proj, blue, teal, amber, violet, sw, slate }

    var label: String
    var swatch: Swatch

    init?(_ raw: Any?) {
        guard let row = raw as? [String: Any], let label = row["label"] as? String else { return nil }
        self.label = label
        swatch = Swatch(rawValue: row["swatch"] as? String ?? "") ?? .slate
    }
}

/// `JobManagerRoster` for `jobManagerDisplayName`: the open organisation's `managers` catalogue rows, every users
/// document of the organisation (not folded) and its id. Built once per change of its inputs; `key` is the digest of
/// its JSON, so each card's answer is kept per roster.
struct RulebookJobManagerRoster {
    let json: [String: Any]
    let key: String

    /// A `managers` catalogue row as the card reads it, by its stored document id.
    static func catalogueRow(_ manager: Manager) -> [String: Any] {
        [
            "id": manager.firestoreDocumentId,
            "firstName": manager.firstName,
            "lastName": manager.lastName,
            "email": manager.email,
            "isActive": manager.isActive,
        ]
    }

    /// A users document as the card reads it (`JobManagerCardAccount`). `role` is the level the job manager picker
    /// reads (`AnnualLeaveApproval.rolePayload`, as `JobManagerRulebook.row`), so the card and the picker agree on who
    /// is a current manager. Everybody here is on the open company's list, so the company their account names is not given:
    /// somebody whose own company is another one is named like everybody else, as the picker offers them.
    @MainActor static func accountRow(_ user: AppUser) -> [String: Any] {
        var row: [String: Any] = [
            "id": user.id,
            "firstName": user.firstName,
            "surname": user.surname,
            "email": user.email,
            "isActive": user.isActive,
            "passwordSet": user.passwordSet,
            "isSuperAdmin": user.isSuperAdmin,
            "role": AnnualLeaveApproval.rolePayload(user),
            "permissions": [
                "manager": user.permissions.manager,
                "adminAccess": user.permissions.adminAccess,
                "operativeMode": user.permissions.operativeMode,
            ],
        ]
        if let status = user.status { row["status"] = status }
        return row
    }

    init(json: [String: Any]) {
        self.json = json
        let text = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        key = CanonicalBusinessEngine.memoDigestKey("JobManagerRoster", argumentsJSON: text)
    }

    @MainActor private static var last: (managers: [Manager], users: [AppUser], organizationId: String, roster: RulebookJobManagerRoster)?

    /// The roster from what this device has loaded for the open organisation: the managers list
    /// (`OperativeStore.allManagers`) and `UserStore.unfoldedOrganizationUsers` (empty while the roster has not loaded,
    /// when the rulebook names each catalogue row as stored). `organizationId` is
    /// `OrganizationRulebookContext.organizationId`. Rebuilt only when an input changes.
    @MainActor static func current(managers: [Manager], users: [AppUser], organizationId: String? = OrganizationRulebookContext.organizationId) -> RulebookJobManagerRoster {
        let org = organizationId ?? ""
        if let last, last.organizationId == org, last.managers == managers, last.users == users { return last.roster }
        let roster = RulebookJobManagerRoster(json: [
            "managers": managers.map(catalogueRow),
            "users": users.map(accountRow),
            "organizationId": org,
        ])
        last = (managers, users, org, roster)
        return roster
    }
}

extension CanonicalBusinessEngine {
    nonisolated private static let managerLineMemo = RulebookAnswerMemo<String, String>(limit: 1024)

    /// `now` as the card functions take it: the organisation day key when the organisation zone is asked (the answers
    /// depend only on the day, so they are kept per day), else the instant.
    nonisolated private static func cardNow(_ now: Date, timeZone: String) -> String {
        timeZone == OrganizationRulebookContext.timeZoneIdentifier ? OrganizationRulebookContext.dayKey(now) : isoString(from: now)
    }

    /// `worksCardProgress(job, now, timeZone)` → 0–100 (whole organisation days; completed or inactive 100). Nil when
    /// the script did not answer.
    @MainActor static func worksCardProgress(
        _ job: Project,
        now: Date = Date(),
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> Int? {
        (worksValue("worksCardProgress", [job.worksListJSON(index: 0), cardNow(now, timeZone: timeZone), timeZone]) as? NSNumber)?.intValue
    }

    /// `worksCardDeadline(job, now, timeZone)`: the days chip. Nil when the script did not answer.
    @MainActor static func worksCardDeadline(
        _ job: Project,
        now: Date = Date(),
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> RulebookWorksCardDeadline? {
        RulebookWorksCardDeadline(worksValue("worksCardDeadline", [job.worksListJSON(index: 0), cardNow(now, timeZone: timeZone), timeZone]))
    }

    /// `jobTypeDisplay(job)`: the type chip's words (stored case) and colour. Nil when the script did not answer.
    @MainActor static func jobTypeDisplay(_ job: Project) -> RulebookJobTypeDisplay? {
        let fields: [String: Any] = [
            "jobType": job.storedJobType ?? job.jobType.rawValue,
            "customJobType": job.customJobType ?? NSNull(),
        ]
        return RulebookJobTypeDisplay(worksValue("jobTypeDisplay", [fields]))
    }

    /// `jobManagerDisplayName(job, roster)`: every current manager joined by ", ", '' when nobody can be named (the
    /// row is hidden). Kept per roster and job manager fields. Nil when the script did not answer.
    @MainActor static func jobManagerDisplayName(_ job: Project, roster: RulebookJobManagerRoster) -> String? {
        let fields = job.worksCardManagerJSON
        let compute: () -> String? = { callJSON("jobManagerDisplayName", arguments: [fields, roster.json]) as? String }
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return compute() }
        return managerLineMemo.value(for: roster.key + "|" + text, compute: compute)
    }

    /// `worksListSearch(jobs, query)`: the jobs a list search keeps, in order (an empty query keeps every job). The
    /// jobs unchanged when the script did not answer.
    @MainActor static func worksListSearch(_ jobs: [Project], query: String) -> [Project] {
        worksJobs("worksListSearch", jobs: jobs, extra: [query]) { job, index in
            var row = job.worksSearchFields
            row["id"] = job.documentId
            row["_i"] = index
            return row
        } ?? jobs
    }
}
