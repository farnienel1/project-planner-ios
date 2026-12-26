//
//  ScheduleBookingConflictSupport.swift
//  Project Planner
//
//  Annual leave, project/small-works, and My Schedule clash detection for scheduling flows.
//

import Foundation

// MARK: - Bookable people

struct ScheduleBookablePerson: Identifiable, Hashable {
    let operativeId: UUID
    let userId: String?
    let name: String
    let email: String
    let roleLabel: String
    let tradeLabel: String
    let hasPastBookingOnProject: Bool
    /// Every in-app id this person's bookings may carry (`bookingIdsForAccount`), so a booking under an old
    /// catalogue id or invite id still shows as a clash when they are booked again.
    var bookingIds: Set<UUID> = []

    var id: UUID { operativeId }

    func owns(_ booking: Booking) -> Bool {
        booking.operativeId == operativeId || bookingIds.contains(booking.operativeId)
    }
}

/// RULEBOOK 1.101.0 §11: a booking opened for editing from Scheduling selects the person on the people list who owns
/// it. New bookings are filed under the person's login account (`bookingPersonIdForWrite`) while the list is keyed by
/// their Operatives row, so the booking's own person id is often not a list id. The booking keeps its own id as the
/// replace target; only the selection and the per-person maps use the list id.
enum ScheduleEditPrefill {
    static func personId(
        for booking: Booking,
        in people: [ScheduleBookablePerson],
        sameAs: ((UUID) -> Set<UUID>)? = nil
    ) -> UUID {
        if let exact = people.first(where: { $0.operativeId == booking.operativeId }) { return exact.operativeId }
        if let owner = people.first(where: { $0.owns(booking) }) { return owner.operativeId }
        if let sameAs, let owner = people.first(where: { sameAs($0.operativeId).contains(booking.operativeId) }) {
            return owner.operativeId
        }
        return booking.operativeId
    }

    /// RULEBOOK 1.102.0 §11 (owner decision 2 Dec, (a): pending people cannot be booked; existing bookings stay shown).
    /// Splits an edited group's bookings into those the bookable list can edit and those it cannot — a person whose
    /// sign-up is pending (`personSignUpPending`) is not on the list (`ScheduleBookablePersonBuilder`). Those bookings are
    /// shown and kept exactly as they are: never dropped, never re-booked, and the person is not made addable.
    static func splitGroup(
        _ bookings: [Booking],
        people: [ScheduleBookablePerson],
        sameAs: ((UUID) -> Set<UUID>)? = nil
    ) -> (editable: [Booking], kept: [Booking]) {
        var editable: [Booking] = []
        var kept: [Booking] = []
        for booking in bookings {
            let personId = personId(for: booking, in: people, sameAs: sameAs)
            if people.contains(where: { $0.operativeId == personId }) {
                editable.append(booking)
            } else {
                kept.append(booking)
            }
        }
        return (editable, kept)
    }

    /// The group edit prefill runs only once the people have loaded (users not loading, the Operatives list loaded at
    /// least once for this organisation — `OperativeStore.operativesLoadedForOpenOrganization`, never only "not loading",
    /// which is also true before the load starts — and the roster not empty: the editor is on it), so an empty or not yet
    /// loaded bookable list never puts every booking among the kept ones ("Not bookable — this booking is kept as it is.").
    static func groupPrefillReady(usersLoading: Bool, operativesLoaded: Bool, rosterCount: Int) -> Bool {
        !usersLoading && operativesLoaded && rosterCount > 0
    }

    /// Shown on a group edit while its prefill waits for the people list (UI only).
    static let waitingForPeopleNote = "Loading people…"
    /// Offline, or a people load failed or left the roster empty: the group can't be edited until the list loads.
    static let waitingForPeopleStalledNote = "This booking can't be edited until the people list loads. Check your connection and try again."
    /// The people are loaded but the edited group has no bookings in this phone's schedule (deleted elsewhere, or
    /// outside the loaded days).
    static let groupMissingNote = "This booking is no longer on the schedule."

    /// Why a group edit's prefill has not been applied (UI only; the prefill itself waits for `groupPrefillReady`).
    enum GroupPrefillWaitState: Equatable { case loading, cannotLoad, groupMissing }

    /// A load in progress always shows the spinner, even with an older error still set. People ready (and the schedule
    /// not loading) but no prefill: the group is not on the schedule. Otherwise: offline, a failed people load, or the
    /// roster still empty after the Operatives list answered and users stopped loading → can't load; else loading.
    static func groupPrefillWaitState(
        usersLoading: Bool,
        usersFailed: Bool,
        operativesLoading: Bool,
        operativesFailed: Bool,
        operativesLoaded: Bool,
        rosterCount: Int,
        bookingsLoading: Bool,
        isOnline: Bool
    ) -> GroupPrefillWaitState {
        if groupPrefillReady(usersLoading: usersLoading, operativesLoaded: operativesLoaded, rosterCount: rosterCount) {
            return bookingsLoading ? .loading : .groupMissing
        }
        if usersLoading || operativesLoading { return .loading }
        if !isOnline || usersFailed || operativesFailed { return .cannotLoad }
        if operativesLoaded && rosterCount == 0 { return .cannotLoad }
        return .loading
    }

    static func groupPrefillWaitNote(_ state: GroupPrefillWaitState) -> String {
        switch state {
        case .loading: return waitingForPeopleNote
        case .cannotLoad: return waitingForPeopleStalledNote
        case .groupMissing: return groupMissingNote
        }
    }

    static let keptPendingNote = "Sign-up pending — this booking is kept as it is."
    static let keptNotBookableNote = "Not bookable — this booking is kept as it is."

    /// Why a kept booking's person is left out: "Sign-up pending" only when their account (or the Operatives row on a
    /// pending invite's email) has not finished sign-up (`personSignUpPending`); anyone else left out (inactive,
    /// deactivated, deleted) reads a neutral "Not bookable".
    @MainActor
    static func keptBookingNote(_ booking: Booking, users: [AppUser], operatives: [Operative]) -> String {
        if let account = BookablePeople.accountForRow(users, ids: [booking.storedOperativeId]) {
            return BookablePeople.signUpPending(account) ? keptPendingNote : keptNotBookableNote
        }
        if let row = operatives.first(where: { $0.id == booking.operativeId }),
           BookablePeople.pendingOnlyEmails(users).contains(BookablePeople.emailKey(row.email)) {
            return keptPendingNote
        }
        return keptNotBookableNote
    }

    /// The booking an edited day saves over: the copy on this phone. One that went while the form was open (deleted on
    /// another device) is the copy the form opened with, so the day stays an edit and `BookingStore` refuses it
    /// (`editedBookingGoneMessage`); it is never made again as a new booking.
    static func bookingToEdit(_ id: UUID, live: [Booking], opened: [UUID: Booking]) -> Booking? {
        live.first { $0.id == id } ?? opened[id]
    }

    /// The group id an edit saves: a fresh one for several people, none for one — but when bookings of the group are
    /// kept as they are (`splitGroup`), the edited group's own id, so the kept bookings stay in the group with the rest.
    static func savedGroupId(editingGroupId: String?, keptCount: Int, bookedPeopleCount: Int, newId: () -> String = { UUID().uuidString }) -> String? {
        if keptCount > 0, let editingGroupId, !editingGroupId.isEmpty { return editingGroupId }
        return bookedPeopleCount > 1 ? newId() : nil
    }

    /// RULEBOOK §25 (`overtimeMultiplierMoveFields`): the own overtime rate a booking has after an edit here, as the Daily
    /// Overview sheet. The rate is on the screen for custom hours only; for AM, PM and Full day the booking keeps its own
    /// (before, an edited group dropped it: 24 Dec, fault 1).
    static func savedRate(existing: Booking, choice: OperativeDayBookingChoice, on day: Date) -> Double? {
        CanonicalBusinessEngine.savedOtMultiplierOverride(
            stored: existing.otMultiplierOverride,
            chosen: choice.otMultiplierOverride,
            rateShown: choice.timeSlot == .customHours,
            on: day
        )
    }
}

enum ScheduleBookablePersonBuilder {
    /// Operative catalogue plus operative user documents that have no matching operative.
    /// `listedCurrentLabourPeople` already drops an anonymised deleted profile. RULEBOOK 1.102.0 §11 (owner decision
    /// 2 Dec, (a)): only `isBookablePerson` users are offered — never a pending invite — and an Operatives row on a
    /// pending invite's email is left out unless a signed-up users document shares that email (web
    /// `buildSchedulablePeople`). Existing bookings of a pending person are not touched.
    /// `labourBookingKind` decides who is an operative. A user id that is not a UUID (a Firebase Auth uid)
    /// gets `Booking.internalOperativeId(for:)`, and saves write that uid back (web #189).
    /// This does not write `operativeProfiles`.
    @MainActor
    static func operativesForScheduling(
        operatives sourceOperatives: [Operative],
        users sourceUsers: [AppUser]
    ) -> [Operative] {
        let pendingEmails = BookablePeople.pendingOnlyEmails(sourceUsers)
        let operatives = (CanonicalBusinessEngine.listedCurrentLabourPeople(sourceOperatives) ?? sourceOperatives)
            .filter { !pendingEmails.contains(emailKey($0.email)) }
        let users = (CanonicalBusinessEngine.listedCurrentLabourPeople(sourceUsers) ?? sourceUsers)
            .filter { BookablePeople.isBookable($0) }
        var rows = operatives
        var seenEmails = Set(operatives.map { emailKey($0.email) }.filter { !$0.isEmpty })
        var seenIds = Set(operatives.map(\.id))
        for user in users where labourKind(user) == "operative" {
            let email = emailKey(user.email)
            if !email.isEmpty, seenEmails.contains(email) { continue }
            // Booked under the users id only when the rulebook counts it as this account's (`bookingIdsForAccount`).
            guard let id = AccountLabourBooking.bookingOperativeId(for: user, operatives: sourceOperatives),
                  seenIds.insert(id).inserted else { continue }
            rows.append(operativeRecord(from: user, id: id))
            if !email.isEmpty { seenEmails.insert(email) }
        }
        return rows
    }

    /// The people of `build` booked as labour (`bookings`): the active rows, or every row when none is active. A manager
    /// or admin on the people list who is not here is a manager booking (`ScheduleBookingSavePeople`).
    @MainActor
    static func labourRows(operatives: [Operative], users: [AppUser]) -> [Operative] {
        let current = operativesForScheduling(operatives: operatives, users: users)
        let active = current.filter(\.isActive)
        return active.isEmpty ? current : active
    }

    @MainActor
    static func build(
        operatives sourceOperatives: [Operative],
        users sourceUsers: [AppUser],
        projectId: UUID,
        bookings: [Booking],
        managerBookings: [ManagerSiteBooking] = []
    ) -> [ScheduleBookablePerson] {
        let operatives = operativesForScheduling(operatives: sourceOperatives, users: sourceUsers)
        // RULEBOOK 1.102.0 §11: a pending invite never speaks for a catalogue row or a manager (web: `accepted`).
        let users = (CanonicalBusinessEngine.listedCurrentLabourPeople(sourceUsers) ?? sourceUsers)
            .filter { !BookablePeople.signUpPending($0) }
        var rows: [ScheduleBookablePerson] = []
        // RULEBOOK 1.34.0 §11 `personDedupeKey`: one row per email, else per id — every person with no email (a ghost)
        // keeps their own row (before 1.34.0 they all shared the key "" and only the first was bookable).
        var seenKeys = Set<String>()

        let pastOperativeIds = Set(
            bookings
                .filter { $0.projectId == projectId && $0.occupiesDay }
                .map(\.operativeId)
        )

        // "On this job" counts a manager's or admin's own bookings there too (`schedulablePeople` `hasBookingOnJob`,
        // which takes `managerSiteBookings`); one not on a job (office, working from home) never counts.
        let managersOnJob = Set(
            managerBookings
                .filter { ($0.locationType == .project || $0.locationType == .smallWork) && $0.locationId == projectId }
                .map { emailKey($0.userId) }
        )

        func hasOwnBookingOnJob(_ user: AppUser?) -> Bool {
            guard let user, !managersOnJob.isEmpty else { return false }
            let ids = [user.id] + user.formerUserIds + user.sameEmailUserIds
            return ids.contains { managersOnJob.contains(emailKey($0)) }
        }

        func append(operative: Operative, user: AppUser?, role: String) {
            let key = GhostRulebook.dedupeKey(id: Booking.operativeMatchKey(for: operative.id), email: operative.email)
            guard !key.isEmpty, seenKeys.insert(key).inserted else { return }
            let bookingIds = (user.map { labourBookingIds(for: $0, operatives: sourceOperatives) } ?? []).union([operative.id])
            rows.append(
                ScheduleBookablePerson(
                    operativeId: operative.id,
                    userId: user?.id,
                    name: operative.name.isEmpty ? operative.email : operative.name,
                    email: operative.email,
                    roleLabel: role,
                    tradeLabel: operative.displayTradeType,
                    hasPastBookingOnProject: !pastOperativeIds.isDisjoint(with: bookingIds) || hasOwnBookingOnJob(user),
                    bookingIds: bookingIds
                )
            )
        }

        let activeOps = operatives.filter(\.isActive)
        for op in activeOps.sorted(by: { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }) {
            let email = op.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            let user = users.first { emailKey($0.email) == email && !email.isEmpty }
                ?? users.first { $0.id == Booking.operativeMatchKey(for: op.id) }
            let role: String = {
                guard let user else { return "Operative" }
                if user.permissions.adminAccess || user.isSuperAdmin { return "Admin" }
                if user.permissions.manager { return "Manager" }
                return "Operative"
            }()
            append(operative: op, user: user, role: role)
        }

        for user in users where BookablePeople.isBookable(user) && labourKind(user) == "manager" {
            let email = user.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            guard !seenKeys.contains(GhostRulebook.dedupeKey(id: user.id, email: user.email)) else { continue }
            // A manager with no catalogue row is booked under their user id, like an operative.
            guard let op = operatives.first(where: {
                !email.isEmpty && $0.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == email
            }) ?? AccountLabourBooking.bookingOperativeId(for: user, operatives: sourceOperatives)
                .map({ operativeRecord(from: user, id: $0) }) else { continue }
            let role = user.permissions.adminAccess || user.isSuperAdmin ? "Admin" : "Manager"
            append(operative: op, user: user, role: role)
        }

        return rows
    }

    /// `labourBookingKind` for a profile: "operative", "manager", or nil (not bookable labour).
    static func labourKind(_ user: AppUser) -> String? {
        CanonicalBusinessEngine.labourBookingKind(CanonicalLabourKindPerson(
            isActive: user.isActive,
            isOperativeMode: user.permissions.operativeMode || user.role == .operative,
            isManager: user.permissions.manager || user.role == .manager,
            isAdmin: user.permissions.adminAccess || user.role == .admin,
            isSuperAdmin: user.isSuperAdmin
        ))
    }

    private static func emailKey(_ value: String) -> String {
        value.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @MainActor
    private static func operativeRecord(from user: AppUser, id: UUID) -> Operative {
        Operative(
            id: id,
            firstName: user.firstName,
            lastName: user.surname,
            email: user.email,
            phone: user.mobileNumber,
            startDate: user.createdAt,
            isActive: user.isActive,
            hourlyRate: user.hourlyRate,
            dayRate: user.dayRate,
            tradeTypePreset: user.tradeTypePreset,
            tradeTypeCustom: user.tradeTypeCustom,
            createdAt: user.createdAt,
            updatedAt: user.createdAt
        )
    }
}

// MARK: - Conflict rows

enum ScheduleConflictKind: Equatable {
    case approvedAnnualLeave
    case pendingAnnualLeave
    case projectBooking
    case smallWorksBooking
    case myScheduleItem
}

struct ScheduleConflictRow: Identifiable, Hashable {
    let id: String
    let operativeId: UUID
    let date: Date
    let kind: ScheduleConflictKind
    let title: String
    let detail: String
    /// Approved AL and auto-excluded days do not require acknowledgement.
    let requiresAcknowledgement: Bool
    /// The line under the person and day in the shared conflict row (`BookingConflictRowView`): "Annual leave booked ·
    /// AM" for leave (`bookingLeaveConflicts`), "Already booked · time · job" for a double booking.
    var conflictDetail: String? = nil
    /// RULEBOOK 1.41.0 §5: every existing booking this person-day's double-booking row overlaps, set only when the
    /// viewer may delete all of them (`bookingReplaceOffer`) and the script answered which ones overlap, so the row
    /// offers Replace and Replace removes them all (review 1.41 #7, #9).
    var replaceRefs: [RulebookBookingReplaceRef]? = nil

    static func rowId(operativeId: UUID, date: Date, kind: ScheduleConflictKind, suffix: String = "") -> String {
        let day = OrganizationRulebookContext.calendar.startOfDay(for: date).timeIntervalSince1970
        return "\(operativeId.uuidString)|\(Int(day))|\(kind)|\(suffix)"
    }

    /// The day at the front of a row title ("7 Nov 2026"), in the organisation zone (RULEBOOK §1), never the device's.
    static func dayTitle(_ day: Date) -> String {
        day.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: OrganizationRulebookContext.timeZone))
    }
}

enum ScheduleWarningTriangleColor {
    case none
    case orange
    case red
}

struct SchedulePersonConflictSummary {
    let operativeId: UUID
    let rows: [ScheduleConflictRow]
    let triangle: ScheduleWarningTriangleColor
    let hasUnactionedRows: Bool
    let effectiveSelectedDates: [Date]
    let droppedApprovedLeaveDates: [Date]
}

// MARK: - Engine

enum ScheduleBookingConflictEngine {
    static func linkedUserId(for operative: Operative, users: [AppUser]) -> String? {
        let email = operative.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        // A row with no email (a converted ghost, RULEBOOK 1.34.0) is the account it is kept under — its id or
        // `linkedUserId` (`OperativeStore.operativeRow(for:in:)`) — never the first account with an empty email.
        guard !email.isEmpty else {
            return users.first { OperativeStore.operativeRow(for: $0, in: [operative]) != nil }?.id
        }
        return users.first {
            $0.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == email
        }?.id
    }

    /// RULEBOOK 1.16.0 §5, §9 `bookingLeaveConflicts`: approved and pending leave on the selected days whose window
    /// overlaps this booking's slot, as purple rows the booker ticks (keep) or drops. Replaces the old app-side
    /// holiday match (device calendar, any slot, approved days dropped without asking).
    static func leaveConflictRows(
        person: ScheduleBookablePerson,
        sortedDates: [Date],
        choice: OperativeDayBookingChoice,
        holidays: [HolidayBooking],
        policy: OrgPayrollTimePolicy
    ) -> [ScheduleConflictRow] {
        let stored = Booking.operativeMatchKey(for: person.operativeId)
        let others = person.bookingIds
            .map { Booking.operativeMatchKey(for: $0) }
            .filter { $0 != stored }
            .sorted()
        // RULEBOOK 1.133.0 (P76, review of #370): the rule's leave-check person is laid over, as on web's wizard.
        let leavePerson = BookingLeaveConflictInputs.withLeaveCheckPersonFromSnapshots(BookingLeaveConflictInputs.Person(
            id: stored,
            userId: person.userId,
            operativeIds: others,
            email: person.email
        ))
        let conflicts = BookingLeaveConflictInputs.conflicts(
            people: [leavePerson],
            dates: sortedDates,
            holidays: holidays,
            users: RulebookRosterSnapshot.users,
            policy: policy,
            timeSlot: choice.timeSlot.rawValue,
            workStartTime: choice.workStartTime,
            workEndTime: choice.workEndTime
        )
        var dateByKey: [String: Date] = [:]
        for date in sortedDates { dateByKey[OrganizationRulebookContext.dayKey(date)] = date }
        // Days and their labels are organisation-zone days (RULEBOOK §1), never the device calendar.
        let calendar = OrganizationRulebookContext.calendar
        return conflicts.compactMap { conflict in
            guard let date = dateByKey[conflict.dayKey] else { return nil }
            let day = calendar.startOfDay(for: date)
            let kind: ScheduleConflictKind = conflict.isPending ? .pendingAnnualLeave : .approvedAnnualLeave
            return ScheduleConflictRow(
                id: ScheduleConflictRow.rowId(operativeId: person.operativeId, date: day, kind: kind, suffix: conflict.leaveId),
                operativeId: person.operativeId,
                date: day,
                kind: kind,
                title: "\(ScheduleConflictRow.dayTitle(day)) — \(conflict.detail)",
                detail: "Tick to book anyway, or ✕ to drop this day.",
                requiresAcknowledgement: true,
                conflictDetail: conflict.detail
            )
        }
    }

    /// What `buildConflictRows` depends on. The stores enter by revision, so a list redraw (a tap, a tick) reuses the
    /// rows instead of re-running the leave check (`bookingLeaveConflicts`) and the overlap scan for every person.
    private struct ConflictRowsKey: Hashable {
        let person: ScheduleBookablePerson
        let dates: [Date]
        let choice: OperativeDayBookingChoice
        let projectId: UUID
        let policy: OrgPayrollTimePolicy
        let excludingBookingIds: Set<UUID>
        let bookings: Int
        let managerBookings: Int
        let holidays: Int
        let projects: Int
        let roster: Int
        let timeZone: String
    }

    private static var conflictRowsCache: [ConflictRowsKey: [ScheduleConflictRow]] = [:]

    static func buildConflictRows(
        person: ScheduleBookablePerson,
        selectedDates: Set<Date>,
        choice: OperativeDayBookingChoice,
        projectId: UUID,
        projectStore: ProjectStore,
        bookingStore: BookingStore,
        managerScheduleStore: ManagerScheduleStore,
        holidayStore: HolidayStore,
        policy: OrgPayrollTimePolicy,
        excludingBookingIds: Set<UUID>
    ) -> [ScheduleConflictRow] {
        guard !selectedDates.isEmpty else { return [] }
        let key = ConflictRowsKey(
            person: person,
            dates: selectedDates.sorted(),
            choice: choice,
            projectId: projectId,
            policy: policy,
            excludingBookingIds: excludingBookingIds,
            bookings: bookingStore.revision,
            managerBookings: managerScheduleStore.revision,
            holidays: holidayStore.revision,
            projects: projectStore.revision,
            roster: RulebookRosterSnapshot.revision,
            timeZone: OrganizationRulebookContext.timeZoneIdentifier
        )
        if let cached = conflictRowsCache[key] { return cached }
        let rows = computeConflictRows(
            person: person,
            selectedDates: selectedDates,
            choice: choice,
            projectId: projectId,
            projectStore: projectStore,
            bookingStore: bookingStore,
            managerScheduleStore: managerScheduleStore,
            holidayStore: holidayStore,
            policy: policy,
            excludingBookingIds: excludingBookingIds
        )
        if conflictRowsCache.count > 400 { conflictRowsCache.removeAll() }
        conflictRowsCache[key] = rows
        return rows
    }

    private static func computeConflictRows(
        person: ScheduleBookablePerson,
        selectedDates: Set<Date>,
        choice: OperativeDayBookingChoice,
        projectId: UUID,
        projectStore: ProjectStore,
        bookingStore: BookingStore,
        managerScheduleStore: ManagerScheduleStore,
        holidayStore: HolidayStore,
        policy: OrgPayrollTimePolicy,
        excludingBookingIds: Set<UUID>
    ) -> [ScheduleConflictRow] {
        guard !selectedDates.isEmpty else { return [] }
        let sortedDates = selectedDates.sorted()
        var rows: [ScheduleConflictRow] = []
        let calendar = OrganizationRulebookContext.calendar

        let probeBooker = "Schedule"
        let leaveRows = leaveConflictRows(
            person: person,
            sortedDates: sortedDates,
            choice: choice,
            holidays: holidayStore.bookings,
            policy: policy
        )
        for date in sortedDates {
            let day = calendar.startOfDay(for: date)
            let probe = choice.bookingProbe(
                operativeId: person.operativeId,
                projectId: projectId,
                date: day,
                bookedBy: probeBooker
            )

            rows.append(contentsOf: leaveRows.filter { calendar.isDate($0.date, inSameDayAs: day) })

            // RULEBOOK 1.23.0 §5 `CanonicalBusinessEngine.bookingRequestClashIds`: the person's bookings that day (and an
            // overnight one from the day before) whose slot overlaps this one, both under the booked day's working
            // hours (`day` = the policy state), never today's.
            // 1.53.0: and the day after (this booking crossing midnight into the next morning).
            let windowKeys = BookingClashWindow.dayKeys(around: day)
            let candidateProjectBookings = bookingStore.bookings.filter { booking in
                person.owns(booking) &&
                    windowKeys.contains(OrganizationRulebookContext.dayKey(booking.date)) &&
                    booking.occupiesDay &&
                    !excludingBookingIds.contains(booking.id)
            }
            let candidateManagerBookings: [ManagerSiteBooking] = person.userId.map { uid in
                managerScheduleStore.managerSiteBookings.filter { booking in
                    booking.userId == uid &&
                        windowKeys.contains(OrganizationRulebookContext.dayKey(booking.date))
                }
            } ?? []
            let answered = CanonicalBusinessEngine.bookingRequestClashIds(
                request: probe.rulebookClashBooking,
                existing: candidateProjectBookings.map(\.rulebookClashBooking)
                    + candidateManagerBookings.map(\.rulebookClashBooking),
                day: CanonicalBusinessEngine.bookingDayInput(policy: policy)
            )
            // The warning still shows when the script does not answer (every candidate counts); Replace does not.
            let clashIds = Set((answered ?? (candidateProjectBookings.map(\.id.uuidString) + candidateManagerBookings.map(\.id.uuidString))).map { $0.lowercased() })
            let labourHits = candidateProjectBookings.filter { clashIds.contains($0.id.uuidString.lowercased()) }
            let managerHits = candidateManagerBookings.filter { clashIds.contains($0.id.uuidString.lowercased()) }
            guard !labourHits.isEmpty || !managerHits.isEmpty else { continue }

            // Review 1.41 #7 (as web): ONE double-booking row per person-day listing every overlapping booking.
            var parts: [(time: String, place: String)] = []
            var kind: ScheduleConflictKind?
            for existing in labourHits {
                let existingProject = projectStore.projects.first(where: { $0.id == existing.projectId })
                    ?? projectStore.smallWorks.first(where: { $0.id == existing.projectId })
                let jobLabel: String = {
                    guard let p = existingProject else { return "Another booking" }
                    return "\(p.jobNumber) \(p.siteName)"
                }()
                if kind == nil { kind = existingProject?.isSmallWorksDocument == true ? .smallWorksBooking : .projectBooking }
                parts.append((existing.scheduleLabel(policy: policy), jobLabel))
            }
            for msb in managerHits {
                let location = myScheduleLocationLabel(msb, projectStore: projectStore)
                let timeLabel = msb.workStartTime.flatMap { s in
                    msb.workEndTime.map { e in "\(s)–\(e)" }
                } ?? msb.timeSlot.displayName
                if kind == nil { kind = .myScheduleItem }
                parts.append((timeLabel, location))
            }
            let rowKind = kind ?? .projectBooking
            let times = parts.map(\.time).joined(separator: ", ")
            rows.append(
                ScheduleConflictRow(
                    id: ScheduleConflictRow.rowId(operativeId: person.operativeId, date: day, kind: rowKind, suffix: "clash"),
                    operativeId: person.operativeId,
                    date: day,
                    kind: rowKind,
                    title: "\(ScheduleConflictRow.dayTitle(day)) — \(times)",
                    detail: parts.map(\.place).joined(separator: ", "),
                    requiresAcknowledgement: true,
                    conflictDetail: "Already booked · " + parts.map { "\($0.time) · \($0.place)" }.joined(separator: " · "),
                    replaceRefs: answered == nil
                        ? nil
                        : CanonicalBusinessEngine.bookingReplaceOffer(labour: labourHits, manager: managerHits)
                )
            )
        }
        return rows
    }

    static func summarizePerson(
        person: ScheduleBookablePerson,
        selectedDates: Set<Date>,
        isSelected: Bool,
        choice: OperativeDayBookingChoice,
        projectId: UUID,
        projectStore: ProjectStore,
        bookingStore: BookingStore,
        managerScheduleStore: ManagerScheduleStore,
        holidayStore: HolidayStore,
        policy: OrgPayrollTimePolicy,
        excludingBookingIds: Set<UUID>,
        manuallyExcludedDays: Set<Date>,
        acknowledgedRowIds: Set<String>,
        struckRowIds: Set<String>
    ) -> SchedulePersonConflictSummary? {
        guard isSelected else { return nil }
        let rows = buildConflictRows(
            person: person,
            selectedDates: selectedDates,
            choice: choice,
            projectId: projectId,
            projectStore: projectStore,
            bookingStore: bookingStore,
            managerScheduleStore: managerScheduleStore,
            holidayStore: holidayStore,
            policy: policy,
            excludingBookingIds: excludingBookingIds
        )
        // RULEBOOK 1.16.0: approved leave is no longer dropped without asking; it is a row to tick or drop like the rest.
        let approvedDates: Set<Date> = []
        let calendar = OrganizationRulebookContext.calendar
        let autoExcluded = manuallyExcludedDays
        let struckDates = Set(
            rows.filter { struckRowIds.contains($0.id) }.map { calendar.startOfDay(for: $0.date) }
        )
        let effective = selectedDates
            .map { calendar.startOfDay(for: $0) }
            .filter { !autoExcluded.contains($0) && !struckDates.contains($0) }
            .sorted()

        let unactioned = rows.filter { row in
            guard row.requiresAcknowledgement else { return false }
            return !acknowledgedRowIds.contains(row.id) && !struckRowIds.contains(row.id)
        }
        let hasBookingClash = rows.contains { $0.kind != .approvedAnnualLeave && $0.kind != .pendingAnnualLeave }
            || rows.contains { $0.kind == .pendingAnnualLeave }
        let hasOnlyAL = !rows.isEmpty && rows.allSatisfy {
            $0.kind == .approvedAnnualLeave || $0.kind == .pendingAnnualLeave
        }
        let triangle: ScheduleWarningTriangleColor = {
            if unactioned.isEmpty && rows.isEmpty { return .none }
            if unactioned.contains(where: { $0.kind != .approvedAnnualLeave && $0.kind != .pendingAnnualLeave }) { return .red }
            if unactioned.contains(where: { $0.kind == .pendingAnnualLeave }) && hasBookingClash { return .red }
            if !unactioned.isEmpty { return .orange }
            if !rows.isEmpty && hasOnlyAL { return .orange }
            return .none
        }()

        return SchedulePersonConflictSummary(
            operativeId: person.operativeId,
            rows: rows,
            triangle: triangle,
            hasUnactionedRows: !unactioned.isEmpty,
            effectiveSelectedDates: effective,
            droppedApprovedLeaveDates: approvedDates.sorted()
        )
    }

    static func allActionableRowsResolved(
        people: [ScheduleBookablePerson],
        selectedOperativeIds: Set<UUID>,
        selectedDates: Set<Date>,
        choice: OperativeDayBookingChoice,
        projectId: UUID,
        projectStore: ProjectStore,
        bookingStore: BookingStore,
        managerScheduleStore: ManagerScheduleStore,
        holidayStore: HolidayStore,
        policy: OrgPayrollTimePolicy,
        excludingBookingIds: Set<UUID>,
        manuallyExcludedDaysByOperative: [UUID: Set<Date>],
        acknowledgedRowIds: Set<String>,
        struckRowIds: Set<String>
    ) -> Bool {
        var summaries: [SchedulePersonConflictSummary?] = []
        for person in people where selectedOperativeIds.contains(person.operativeId) {
            summaries.append(summarizePerson(
                person: person,
                selectedDates: selectedDates,
                isSelected: true,
                choice: choice,
                projectId: projectId,
                projectStore: projectStore,
                bookingStore: bookingStore,
                managerScheduleStore: managerScheduleStore,
                holidayStore: holidayStore,
                policy: policy,
                excludingBookingIds: excludingBookingIds,
                manuallyExcludedDays: manuallyExcludedDaysByOperative[person.operativeId] ?? [],
                acknowledgedRowIds: acknowledgedRowIds,
                struckRowIds: struckRowIds
            ))
        }
        return rowsResolvedForSave(summaries, anyPersonSelected: !selectedOperativeIds.isEmpty)
    }

    /// RULEBOOK 1.16.0 §5 (`BOOKING_CONFLICTS_HEADING`, web `conflictsResolved`): Save is on once every conflict row
    /// is ticked (book anyway) or ✕ (drop that day for that person). A person whose every day was dropped is simply
    /// not booked — that never keeps Save off (1.33.1 owner report: ✕ on the only clash left Save grey, ✓ enabled it).
    /// The save then books what is left, or nothing (`ScheduleBookingSaveOutcome.nothingToSave`).
    static func rowsResolvedForSave(_ summaries: [SchedulePersonConflictSummary?], anyPersonSelected: Bool) -> Bool {
        guard anyPersonSelected else { return false }
        return !summaries.contains { $0?.hasUnactionedRows == true }
    }

    private static func myScheduleLocationLabel(_ booking: ManagerSiteBooking, projectStore: ProjectStore) -> String {
        switch booking.locationType {
        case .office:
            return "My Schedule · Office"
        case .workingFromHome:
            return "My Schedule · Working from home"
        case .siteSurvey:
            return "My Schedule · Site survey"
        case .custom:
            let name = booking.customLocationName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty ? "My Schedule · Custom" : "My Schedule · \(name)"
        case .project:
            if let id = booking.locationId,
               let p = projectStore.projects.first(where: { $0.id == id }) {
                return "My Schedule · \(p.jobNumber) \(p.siteName)"
            }
            return "My Schedule · Project"
        case .smallWork:
            if let id = booking.locationId,
               let sw = projectStore.smallWorks.first(where: { $0.id == id }) {
                return "My Schedule · \(sw.jobNumber) \(sw.siteName)"
            }
            return "My Schedule · Small works"
        }
    }
}
