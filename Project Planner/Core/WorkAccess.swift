import Foundation
import UserNotifications

/// Shared visibility + "live people on this job" helpers for Deadlines, Projects, Small Works, and Site Audit.
enum WorkAccess {
    enum JobCatalogue: Equatable {
        case projects
        case smallWorks
        case all

        func includes(_ project: Project) -> Bool {
            switch self {
            case .projects: return !project.isSmallWorksDocument
            case .smallWorks: return project.isSmallWorksDocument
            case .all: return true
            }
        }
    }

    /// RULEBOOK 1.21.0 §21: the jobs of `catalogue` (`worksListMembership`: the collection decides, inactive included,
    /// once by id) that this viewer sees (`visibleJobs`: admins every job; managers by `canSeeJob` less their hide list;
    /// operatives the jobs of their bookings, tasks and deadlines less their hide list). The viewer is matched by
    /// account id and email, never by name. No Swift visibility rule.
    static func visibleWorks(
        from projects: [Project],
        catalogue: JobCatalogue,
        userStore: UserStore,
        operativeStore: OperativeStore,
        bookingStore: BookingStore,
        managerBookings: [ManagerSiteBooking],
        taskStore: ProjectTaskStore?,
        deadlineAssignedProjectIds: Set<UUID> = []
    ) -> [Project] {
        let members: [Project]
        switch catalogue {
        case .projects: members = CanonicalBusinessEngine.worksListMembership(projects, kind: .projects)
        case .smallWorks: members = CanonicalBusinessEngine.worksListMembership(projects, kind: .smallWorks)
        case .all:
            members = CanonicalBusinessEngine.worksListMembership(projects, kind: .projects)
                + CanonicalBusinessEngine.worksListMembership(projects, kind: .smallWorks)
        }
        let context = WorksListContextBuilder.context(
            operatives: operativeStore.allOperatives,
            bookings: bookingStore.bookings,
            managerSiteBookings: managerBookings,
            tasks: taskStore?.tasks ?? [],
            deadlineJobIds: projects.filter { deadlineAssignedProjectIds.contains($0.id) }.map(\.documentId)
        )
        return CanonicalBusinessEngine.visibleJobs(members, viewer: userStore.displayJobAccessViewer, context: context)
    }

    /// RULEBOOK 1.21.0 / 1.21.1 §21 `bookableJobs`: the jobs of `catalogue` this viewer may book onto — visible, not
    /// inactive, and `canWriteBooking` for `bookingCollection` (`bookings`, or `managerSiteBookings` for My Schedule).
    /// The job's start and end dates are never checked (owner decision): a job past its end date or with no end date
    /// stays bookable on any day.
    static func bookableWorks(
        from projects: [Project],
        catalogue: JobCatalogue,
        userStore: UserStore,
        operativeStore: OperativeStore,
        bookingStore: BookingStore,
        managerBookings: [ManagerSiteBooking],
        taskStore: ProjectTaskStore?,
        bookingCollection: String = "bookings"
    ) -> [Project] {
        let members: [Project]
        switch catalogue {
        case .projects: members = CanonicalBusinessEngine.worksListMembership(projects, kind: .projects)
        case .smallWorks: members = CanonicalBusinessEngine.worksListMembership(projects, kind: .smallWorks)
        case .all:
            members = CanonicalBusinessEngine.worksListMembership(projects, kind: .projects)
                + CanonicalBusinessEngine.worksListMembership(projects, kind: .smallWorks)
        }
        let context = WorksListContextBuilder.context(
            operatives: operativeStore.allOperatives,
            bookings: bookingStore.bookings,
            managerSiteBookings: managerBookings,
            tasks: taskStore?.tasks ?? [],
            bookingCollection: bookingCollection
        )
        return CanonicalBusinessEngine.bookableJobs(members, viewer: userStore.displayJobAccessViewer, context: context)
    }

    /// Variations: every admin and every manager, on every job. Assignment does not hide a job.
    /// Operative mode wins, including over a stale admin or manager flag.
    static func canAccessVariations(
        project: Project,
        userStore: UserStore,
        operativeStore: OperativeStore
    ) -> Bool {
        _ = (project, operativeStore)
        guard let user = userStore.displayUser ?? userStore.currentUser else { return false }
        return CanonicalBusinessEngine.canSeeVariations(UserStore.staffAccountRole(for: user))
    }

    /// Home "active projects" — RULEBOOK 1.21.0 §21 `activeJobsCount(jobs, viewer, context, now, timeZone)`: projects
    /// and small works together that the viewer sees (`visibleJobs`, hide lists applied) and that are active today in
    /// the organisation zone — the jobs the lists show under Active. Manager site bookings count only for an account
    /// with no staff role (before 1.21.0 iOS also counted an operative's manager site bookings).
    static func homeActiveProjectCount(
        projects: [Project],
        viewer: JobAccessViewer?,
        operatives: [Operative],
        bookings: [Booking],
        managerBookings: [ManagerSiteBooking],
        tasks: [ProjectTask]
    ) -> Int {
        let context = WorksListContextBuilder.context(
            operatives: operatives,
            bookings: bookings,
            managerSiteBookings: managerBookings,
            tasks: tasks
        )
        return CanonicalBusinessEngine.activeJobsCount(projects, viewer: viewer, context: context)
    }

    /// Roster row for the signed-in account, matched by email only (§10: by account, never by name).
    /// `firstName` / `surname` are kept for callers and no longer used.
    static func signedInOperative(
        email: String?,
        firstName: String?,
        surname: String?,
        operatives: [Operative]
    ) -> Operative? {
        _ = firstName
        _ = surname
        let needle = normalizedEmail(email)
        guard !needle.isEmpty else { return nil }
        // RULEBOOK 1.188.0 (85): of two rows with this email the active one, as on the website; else the first.
        let mine = operatives.filter { normalizedEmail($0.email) == needle }
        return mine.first(where: \.isActive) ?? mine.first
    }

    /// Every operative profile for this email. Bookings are stored on one profile;
    /// My Schedule has to read the others as the same person.
    static func signedInOperativeIds(
        email: String?,
        firstName: String?,
        surname: String?,
        operatives: [Operative],
        users: [AppUser] = []
    ) -> Set<UUID> {
        let needle = normalizedEmail(email)
        // Bookings under the accounts on this email, their former invite ids and their catalogue rows
        // (`bookingIdsForAccount`), so a re-added person with no catalogue row still sees their own days.
        var accountIds = Set<UUID>()
        if !needle.isEmpty {
            for user in users where normalizedEmail(user.email) == needle {
                accountIds.formUnion(labourBookingIds(for: user, operatives: operatives))
            }
            let matches = Set(operatives.filter { normalizedEmail($0.email) == needle }.map(\.id))
            if !matches.isEmpty { return matches.union(accountIds) }
        }
        if let one = signedInOperative(email: email, firstName: firstName, surname: surname, operatives: operatives) {
            return accountIds.union([one.id])
        }
        return accountIds
    }

    /// Auth uid plus every `users` document id for the same email.
    /// An invited account can keep a legacy document id, and bookings are often stored against that id.
    static func signedInAccountIds(
        authUid: String?,
        currentUser: AppUser?,
        organizationUsers: [AppUser],
        email: String? = nil
    ) -> Set<String> {
        var ids = Set<String>()
        func add(_ raw: String?) {
            let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty { ids.insert(trimmed) }
        }
        add(authUid)
        add(currentUser?.id)
        let rawEmail = currentUser?.email ?? email ?? ""
        let needle = rawEmail.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return ids }
        for user in organizationUsers where user.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == needle {
            add(user.id)
            for alias in user.sameEmailUserIds { add(alias) }
        }
        for alias in currentUser?.sameEmailUserIds ?? [] { add(alias) }
        for former in currentUser?.formerUserIds ?? [] { add(former) }
        return ids
    }

    /// `managerSiteBookings.userId` values that are this person: their uid, former invite ids and same-email ids.
    static func managerBookingUserIds(for user: AppUser) -> Set<String> {
        Set([user.id] + user.formerUserIds + user.sameEmailUserIds)
    }

    private static func operativeMatching(email: String, in operatives: [Operative]) -> Operative? {
        signedInOperative(email: email, firstName: nil, surname: nil, operatives: operatives)
    }

    /// The jobs of the tasks assigned to `currentUser` (RULEBOOK §23 `tasksAssignedToViewer`, every id they go by).
    static func taskAssignedProjectIds(
        currentUser: AppUser?,
        taskStore: ProjectTaskStore,
        operatives: [Operative],
        managers: [Manager],
        organizationUsers: [AppUser] = []
    ) -> Set<UUID> {
        Set(TaskAssignmentRulebook.assignedTasks(
            taskStore.tasks,
            viewer: currentUser,
            organizationUsers: organizationUsers,
            operatives: operatives,
            managers: managers
        ).map(\.projectId))
    }

    /// RULEBOOK 1.181.0 `deadlinePeopleForJob` (P631, P632): the people a deadline of this job may be given to, everybody
    /// active, those booked on the job or on one of its tasks first. Without an answer: the active people by name, so the
    /// list is never empty.
    static func deadlinePeopleForJob(
        projectId: UUID,
        userStore: UserStore,
        bookingStore: BookingStore,
        operativeStore: OperativeStore,
        managerScheduleStore: ManagerScheduleStore,
        taskStore: ProjectTaskStore
    ) -> [DLPerson] {
        let input = deadlinePeopleInput(
            projectId: projectId,
            users: userStore.organizationUsers,
            claimedEmails: userStore.organizationUserEmailClaims,
            operatives: operativeStore.allOperatives,
            managers: operativeStore.allManagers,
            bookings: bookingStore.bookings,
            managerSiteBookings: managerScheduleStore.managerSiteBookings,
            tasks: taskStore.tasks
        )
        if let rows = CanonicalBusinessEngine.deadlinePeopleForJob(input) {
            return rows.map { DLPerson(id: $0.id, name: $0.name, subtitle: $0.subtitle, isLive: $0.isLive) }
        }
        return userStore.organizationUsers.filter(\.isActive)
            .map { DLPerson(id: $0.id, name: $0.fullName, subtitle: "", isLive: false) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// The rule's input from what this phone has loaded; only this job's own bookings and tasks. The roster lists a person
    /// once, so their other ids (`sameEmailUserIds`) go with the former ones and a booking filed under any of them counts.
    static func deadlinePeopleInput(
        projectId: UUID,
        users: [AppUser],
        claimedEmails: Set<String>?,
        operatives: [Operative],
        managers: [Manager],
        bookings: [Booking],
        managerSiteBookings: [ManagerSiteBooking],
        tasks: [ProjectTask]
    ) -> [String: Any] {
        [
            "jobId": projectId.uuidString,
            "users": users.map { user in
                var row = GhostRulebook.rosterProfileRow(user)
                for (key, value) in user.permissionSubject { row[key] = value }
                row["formerUserIds"] = user.formerUserIds + user.sameEmailUserIds
                row["tradeTypePreset"] = user.tradeTypePreset.map { $0 as Any } ?? NSNull()
                row["tradeTypeCustom"] = user.tradeTypeCustom.map { $0 as Any } ?? NSNull()
                return row
            },
            "claimedEmails": claimedEmails.map { Array($0).sorted() as Any } ?? NSNull(),
            "operatives": operatives.map { ["id": Booking.operativeMatchKey(for: $0.id), "email": $0.email] as [String: Any] },
            "managers": managers.map { ["id": $0.id.uuidString, "email": $0.email] as [String: Any] },
            "bookings": bookings.filter { $0.projectId == projectId }.map {
                ["operativeId": $0.storedOperativeId, "projectId": projectId.uuidString, "status": $0.status.rawValue] as [String: Any]
            },
            "managerSiteBookings": managerSiteBookings.filter { $0.locationId == projectId }.map {
                ["userId": $0.userId, "locationId": projectId.uuidString, "locationType": $0.locationType.rawValue] as [String: Any]
            },
            "tasks": tasks.filter { $0.projectId == projectId }.map {
                [
                    "projectId": projectId.uuidString,
                    "assignedOperativeIds": $0.allAssignedOperativeIds.map { Booking.operativeMatchKey(for: $0) },
                    "assignedManagerIds": $0.allAssignedManagerIds.map(\.uuidString),
                ] as [String: Any]
            },
        ]
    }

    static func siteAuditRef(_ audit: SiteAudit) -> DLSiteAuditRef {
        let title = audit.customTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return DLSiteAuditRef(
            id: audit.id,
            title: title.isEmpty ? audit.type.rawValue : title,
            typeLabel: audit.type.rawValue,
            date: audit.date,
            itemCount: audit.items.count,
            authorName: audit.authorName,
            jobLine: "\(audit.projectJobNumber) \(audit.projectName)"
        )
    }

    private static func normalizedEmail(_ value: String?) -> String {
        value?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

enum DeadlineLocalNotifications {
    static let idPrefix = "deadline."

    static func reminderIdentifier(deadlineId: UUID) -> String {
        "\(idPrefix)\(deadlineId.uuidString).reminder"
    }

    static func dueIdentifier(deadlineId: UUID) -> String {
        "\(idPrefix)\(deadlineId.uuidString).due"
    }

    static func parsedIdentifier(_ identifier: String) -> (deadlineId: UUID, isDue: Bool)? {
        guard identifier.hasPrefix(idPrefix) else { return nil }
        let rest = String(identifier.dropFirst(idPrefix.count))
        if rest.hasSuffix(".reminder") {
            let uuid = String(rest.dropLast(".reminder".count))
            return UUID(uuidString: uuid).map { ($0, false) }
        }
        if rest.hasSuffix(".due") {
            let uuid = String(rest.dropLast(".due".count))
            return UUID(uuidString: uuid).map { ($0, true) }
        }
        return nil
    }

    /// A deadline's reminder and due-morning notices, in the rulebook's words and at its times
    /// (`deadlineReminderNotices`, RULEBOOK §13). None when it is complete or has no due date.
    static func notices(for item: DLDeadline, projectName: String) -> [RulebookDeadlineNotice] {
        CanonicalBusinessEngine.deadlineReminderNotices(
            title: item.title,
            location: item.location,
            status: item.status.rawValue,
            due: item.due,
            reminderDaysBefore: item.reminderDaysBefore,
            jobName: projectName
        )
    }

    static func reminderFireDate(for item: DLDeadline) -> Date? {
        notices(for: item, projectName: "").first { !$0.isDue }?.fireAt
    }

    static func dueFireDate(for item: DLDeadline) -> Date? {
        notices(for: item, projectName: "").first { $0.isDue }?.fireAt
    }

    /// Whether a deadline is assigned to the person, by any id they go by, without case (as the inbox rows match them).
    static func isAssigned(_ item: DLDeadline, personIds: [String]) -> Bool {
        let mine = Set(personIds.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        return item.assigneeUserIds.contains { mine.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
    }

    static func cancel(deadlineId: UUID) async {
        let ids = [reminderIdentifier(deadlineId: deadlineId), dueIdentifier(deadlineId: deadlineId)]
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }

    static func cancelAll(for items: [DLDeadline]) async {
        for item in items {
            await cancel(deadlineId: item.id)
        }
    }

    /// The alert an inbox row of a deadline rings as.
    static func identifier(for row: AppNotification) -> String? {
        guard let deadlineId = row.relatedId else { return nil }
        return row.type == .deadlineDue ? dueIdentifier(deadlineId: deadlineId) : reminderIdentifier(deadlineId: deadlineId)
    }

    /// One row as it stands: a row written again for another day under the same id is another one.
    static func rowMark(_ row: AppNotification) -> String {
        "\(row.id.uuidString)|\(Int(row.createdAt.timeIntervalSince1970))"
    }

    /// Whether a row still to come is one the deadline has today: open, the person's, and for the same company day.
    static func fits(_ row: AppNotification, _ item: DLDeadline, personIds: [String]) -> Bool {
        guard isAssigned(item, personIds: personIds) else { return false }
        return notices(for: item, projectName: "").contains {
            $0.isDue == (row.type == .deadlineDue)
                && OrganizationRulebookContext.dayKey($0.fireAt) == OrganizationRulebookContext.dayKey(row.createdAt)
        }
    }

    /// This phone's deadline alerts once the inbox answered: one for each row still to come and no other; none at all
    /// while the person has these notices switched off (`allowed`). `outdated`: `rowMark` of rows this phone knows no longer
    /// fit their deadline. `answered` false (nothing read yet): only what is known to be wrong goes.
    static func plan(
        rows: [AppNotification], outdated: Set<String>, allowed: Bool, answered: Bool, pending: [String], now: Date
    ) -> (remove: [String], ring: [AppNotification]) {
        let mine = pending.filter { $0.hasPrefix(idPrefix) }
        guard allowed else { return (mine, []) }
        var next: [String: AppNotification] = [:]
        var standing = Set<String>()
        var wrong = Set<String>()
        for row in rows {
            guard let alertId = identifier(for: row) else { continue }
            guard !outdated.contains(rowMark(row)) else {
                wrong.insert(alertId)
                continue
            }
            standing.insert(alertId)
            guard row.createdAt > now else { continue }
            if let earlier = next[alertId], earlier.createdAt <= row.createdAt { continue }
            next[alertId] = row
        }
        let remove = mine.filter { !standing.contains($0) && (answered || wrong.contains($0)) }
        return (remove, Array(next.values))
    }

    /// Schedules reminder + due-morning local alerts for open deadlines assigned to the signed-in person, in place of
    /// those these deadlines had; the alerts of other jobs stay. None while the person has these notices switched off.
    /// The words name the due day (not "now") and always include the project name.
    static func sync(items: [DLDeadline], currentUserId: String?, projectName: String, allowed: Bool) async {
        let session = LocalNotificationService.shared.alertSession
        await cancelAll(for: items)

        guard allowed, let currentUserId, !currentUserId.isEmpty else { return }
        let personIds = [currentUserId] + RulebookRosterSnapshot.personIds(forUserId: currentUserId)

        for item in items {
            guard item.status != .complete, isAssigned(item, personIds: personIds) else { continue }
            for notice in notices(for: item, projectName: projectName) {
                await LocalNotificationService.shared.scheduleQualificationExpiryOneShot(
                    identifier: notice.isDue ? dueIdentifier(deadlineId: item.id) : reminderIdentifier(deadlineId: item.id),
                    title: notice.title,
                    body: notice.message,
                    fireAt: notice.fireAt,
                    session: session,
                    userInfo: NotificationDeepLink.userInfo(
                        type: notice.isDue ? .deadlineDue : .deadlineReminder,
                        relatedId: item.id,
                        userId: currentUserId
                    )
                )
            }
        }
    }
}
