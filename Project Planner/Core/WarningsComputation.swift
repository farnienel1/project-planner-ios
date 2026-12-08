//
//  WarningsComputation.swift
//  Project Planner
//
//  Warning generation from main-actor snapshots (Swift 6 safe detached compute).
//

import Foundation

// The scan window is CanonicalBusinessEngine.warningScanWindow (`coverageWindow`, `clashScanDays`).
// Qualification, unverified, unbooked, annual-leave, manager-clash and material cut-off rows come from
// that script (`materialCutOffWarningRows`). Clash timelines and the operative clash grouping stay here,
// on the organisation business calendar.

struct WarningsComputationInput: @unchecked Sendable {
    let operatives: [Operative]
    let bookings: [Booking]
    let projects: [Project]
    let users: [AppUser]
    let managerSiteBookings: [ManagerSiteBooking]
    let holidayBookings: [HolidayBooking]
    let payrollTimePolicy: OrgPayrollTimePolicy
    let warningDetection: OrgWarningDetectionSettings
    let coverageStart: Date
    let coverageEnd: Date
    /// Saturday and Sunday after a Monday–Friday week, only when unbooked labour includes weekends.
    var unbookedCoverageEnd: Date? = nil
    let materialOrderCutOffEnabled: Bool
    let materialCutOffOnSaturday: Bool
    let materialCutOffOnSunday: Bool
    /// Minutes since midnight from `materialCutOffClockMinutes`. Empty label means the script did not answer.
    var materialCutOffMinutes: Int = 0
    var materialCutOffLabel: String = ""
    let projectsWithTomorrowBookings: [Project]
    /// Material lines dated for tomorrow (loaded when computing warnings).
    let materialItemsForTomorrow: [MaterialItem]
    var dismissedQualificationKeys: Set<String> = []
    /// `organizations/{orgId}.settings.materialCutOff`. Nil means the script default (16:00, weekends off).
    var materialCutOff: OrgMaterialCutOff? = nil
    /// Bookings around tomorrow. `materialCutOffWarningRows` picks the active ones on tomorrow.
    var materialCutOffBookings: [Booking] = []
    /// Material send records for those jobs. An order record lists the lines it ordered.
    var materialSendRecords: [MaterialSendRecord] = []
    /// `clashScanDays.dayKeys`. Nil checks clashes on the coverage window only (script did not answer).
    var clashDayKeys: [String]? = nil
    /// RULEBOOK 1.10.0 §17: `warningScopeFor(...)` as JSON, passed as `scope` to `unbookedLabourRows`,
    /// `qualificationExpiryRows`, `unverifiedOperativeRows` and `materialCutOffWarningRows`. Nil is everything.
    var warningScopeJSON: Data? = nil
    /// RULEBOOK 1.120.0 §5: the region's bank holidays for `unbookedLabourRows` and `leaveCoverageRows`. Nil reads
    /// `OrganizationBankHolidays.dayKeys` when the snapshot is taken.
    var bankHolidayDayKeys: [String]? = nil
}

struct WarningsComputationSnapshot: Sendable {
    struct OperativeSnapshot: Sendable {
        struct QualificationExpirySnapshot: Sendable {
            let qualificationId: String
            let qualificationName: String
            let expiryDate: Date
        }

        let id: UUID
        let name: String
        let emailLowercased: String
        let isActive: Bool
        let qualificationExpiries: [QualificationExpirySnapshot]
        var isPlaceholder: Bool = false
        var profileWeight: Int = 0
        /// The stored `operatives/{id}` document id (`Operative.documentId`), as web keys qualification rows by
        /// `operative.id`. Empty for a snapshot with no catalogue row.
        var documentId: String = ""
    }

    struct UserSnapshot: Sendable {
        let id: String
        let emailLowercased: String
        let displayName: String
        let isActive: Bool
        let passwordSet: Bool
        let createdAt: Date
        let isOperativeMode: Bool
        let isManager: Bool
        let hasAdminAccess: Bool
        let isSuperAdmin: Bool
        let isAdminRole: Bool
        var sameEmailUserIds: [String] = []
        /// `users/{uid}.formerUserIds`: invite placeholder ids this account replaced (web #189).
        var formerUserIds: [String] = []
        /// `users/{uid}.status` (e.g. `pending`). The script's own sign-up check reads it.
        var status: String? = nil
        /// RULEBOOK 1.34.0 §5, §11: a ghost operative (no login by design) counts as signed up for unbooked labour and
        /// is never an unverified account (`LabourPerson.ghost`, `unverifiedOperativeRows`).
        var isGhost: Bool = false
        /// RULEBOOK 1.53.0: `rosterPeople` inputs (the newer write, a stored name) for the one-per-email fold.
        var updatedAtMs: Double? = nil
        var hasName: Bool = false
    }

    struct ProjectSnapshot: Sendable {
        let id: UUID
        let jobNumber: String
        let siteName: String
        let isSmallWorks: Bool
    }

    struct OperativeBookingSnapshot: Sendable {
        let id: UUID
        let operativeId: UUID
        let projectId: UUID
        let date: Date
        let dayStart: Date
        let isActiveStatus: Bool
        let paidHours: Double
        let scheduleLabel: String
        let clashInterval: (Int, Int)?
        /// Raw slot label for the shared script (`AM`, `PM`, `FULL DAY`, `CUSTOM_HOURS`).
        let timeSlot: String
        let workStart: String?
        let workEnd: String?
    }

    enum ManagerLocationKind: Sendable {
        case project
        case smallWork
        case office
        case workingFromHome
        case siteSurvey
        case custom
    }

    struct ManagerBookingSnapshot: Sendable {
        let id: UUID
        let userId: String
        let date: Date
        let dayStart: Date
        let isFullDaySlot: Bool
        let isBreakRemoved: Bool
        let hasCustomClockTimes: Bool
        let locationKind: ManagerLocationKind
        let locationId: UUID?
        let customLocationName: String?
        let isProjectLikeLocation: Bool
        let paidHours: Double
        let scheduleLabel: String
        let clashInterval: (Int, Int)?
        let timeSlot: String
        let workStart: String?
        let workEnd: String?
    }

    /// One leave record as the rulebook reader returned it (`parseHolidayDocument`): the document id, the
    /// stored `userId` / `operativeId` strings and the organisation-zone day keys, never recomputed here.
    struct HolidaySnapshot: Sendable {
        let id: String
        let userId: String?
        let operativeId: String?
        let startDayKey: String
        let endDayKey: String
        let isApproved: Bool
        /// `FULL DAY`, `AM`, or `PM`. The script decides whether that is a clash or an open half.
        let timeSlot: String
    }

    struct MaterialItemSnapshot: Sendable {
        let projectId: UUID
        let dayStart: Date
        let isOrdered: Bool
        /// Material line id, raw status and organisation day key for `materialCutOffWarningRows`.
        var id: String = ""
        var status: String = ""
        var dayKey: String = ""
    }

    struct MaterialCutOffBookingSnapshot: Sendable {
        let projectId: String
        let status: String
        let dayKey: String
    }

    struct MaterialSendRecordSnapshot: Sendable {
        let requestType: String
        let materialIds: [String]
    }

    struct WarningDetectionSnapshot: Sendable {
        let detectClashes: Bool
        let includeWeekendsForUnbookedLabour: Bool
        let excludedUserIdsFromUnbookedWarnings: Set<String>
    }

    struct PayrollPolicySnapshot: Sendable {
        let standardPaidHours: Double
        let standardDayStart: String
        let standardDayEnd: String
        let breakWindowStart: String
        let breakWindowEnd: String
        let standardUnpaidBreakHours: Double
        let saturdayCountsAsHours: Double
        let sundayCountsAsHours: Double
    }

    let operatives: [OperativeSnapshot]
    let bookings: [OperativeBookingSnapshot]
    let projects: [ProjectSnapshot]
    let users: [UserSnapshot]
    let managerSiteBookings: [ManagerBookingSnapshot]
    let holidayBookings: [HolidaySnapshot]
    let payrollTimePolicy: PayrollPolicySnapshot
    let warningDetection: WarningDetectionSnapshot
    let coverageStart: Date
    let coverageEnd: Date
    var unbookedCoverageEnd: Date? = nil
    let materialOrderCutOffEnabled: Bool
    let materialCutOffOnSaturday: Bool
    let materialCutOffOnSunday: Bool
    var materialCutOffMinutes: Int = 0
    var materialCutOffLabel: String = ""
    let projectsWithTomorrowBookingIds: [UUID]
    let materialItemsForTomorrow: [MaterialItemSnapshot]
    /// Document ids from `organizations/{orgId}/dismissedWarnings`.
    var dismissedQualificationKeys: Set<String> = []
    var materialCutOff: OrgMaterialCutOff? = nil
    var materialCutOffBookings: [MaterialCutOffBookingSnapshot] = []
    var materialSendRecords: [MaterialSendRecordSnapshot] = []
    /// `clashScanDays.dayKeys`. Nil checks clashes on the coverage window.
    var clashDayKeys: Set<String>? = nil
    /// `warningScopeFor(...)` as JSON (RULEBOOK 1.10.0 §17). Nil is everything.
    var warningScopeJSON: Data? = nil
    /// RULEBOOK 1.19.0 §5: the organisation's working-hours policy STATE (`payrollTimePolicyTimeline`, history first) as
    /// JSON, passed as `payrollPolicy` to `unbookedLabourRows` so each day of the window uses its own rules.
    var payrollPolicyStateJSON: Data? = nil
    /// RULEBOOK 1.19.0 §4.6 / §5: `warningDetection.weekendCoverage` (Saturday / Sunday toggles and "Hours to cover").
    var weekendCoverage: OrgWeekendCoverage? = nil
    /// RULEBOOK 1.120.0 §5: the region's bank holidays (day keys); nobody is unbooked on one.
    var bankHolidayDayKeys: [String] = []

    /// The policy state object for a rulebook payload, or nil.
    nonisolated var payrollPolicyState: Any? {
        payrollPolicyStateJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }

    /// The scope object for a rulebook payload, or nil.
    nonisolated var warningScope: Any? {
        warningScopeJSON.flatMap { try? JSONSerialization.jsonObject(with: $0) }
    }
}

enum WarningsComputation {
    /// Builds the sendable snapshot on the MainActor.
    /// With `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, model types/methods are
    /// MainActor-isolated — this must not be `nonisolated`. Callers should window
    /// bookings first; only `generate` runs in `Task.detached`.
    @MainActor
    static func makeSnapshot(from input: WarningsComputationInput) -> WarningsComputationSnapshot {
        let cal = CanonicalBusinessEngine.businessCalendar

        let operatives: [WarningsComputationSnapshot.OperativeSnapshot] = input.operatives.map { operative in
            // RULEBOOK 1.73.0 §5 `assignedQualificationExpiries(row)`: one per assigned qualification id without case,
            // the expiry read by `qualificationExpiryDate` (another letter case found too; an assignment's `endDate`
            // is never an expiry).
            let qualificationExpiries: [WarningsComputationSnapshot.OperativeSnapshot.QualificationExpirySnapshot] =
                operative.rulebookAssignedQualificationExpiries.compactMap { item in
                    guard let id = item["qualificationId"] as? String,
                          let name = item["name"] as? String,
                          let iso = item["expiryIso"] as? String,
                          let expiry = CanonicalBusinessEngine.date(fromIso: iso) else { return nil }
                    return WarningsComputationSnapshot.OperativeSnapshot.QualificationExpirySnapshot(
                        qualificationId: id,
                        qualificationName: name,
                        expiryDate: expiry
                    )
                }
            let foldedName = operative.name.lowercased()
            let foldedEmail = operative.email.lowercased()
            return WarningsComputationSnapshot.OperativeSnapshot(
                id: operative.id,
                name: operative.name,
                emailLowercased: operative.email.lowercased(),
                isActive: operative.isActive,
                qualificationExpiries: qualificationExpiries,
                isPlaceholder: foldedName.contains("placeholder") || foldedEmail.contains("placeholder") || foldedName.contains("initial"),
                profileWeight: operative.qualifications.count + operative.qualificationCertificateURLs.count + operative.qualificationExpiryDates.count,
                documentId: operative.documentId
            )
        }

        let users: [WarningsComputationSnapshot.UserSnapshot] = input.users.map { user in
            WarningsComputationSnapshot.UserSnapshot(
                id: user.id,
                emailLowercased: user.email.lowercased(),
                displayName: user.fullName.isEmpty ? user.email : user.fullName,
                isActive: user.isActive,
                passwordSet: user.passwordSet,
                createdAt: user.createdAt,
                isOperativeMode: user.permissions.operativeMode,
                isManager: user.permissions.manager,
                hasAdminAccess: user.permissions.adminAccess,
                isSuperAdmin: user.isSuperAdmin,
                isAdminRole: user.role == .admin,
                sameEmailUserIds: user.sameEmailUserIds,
                formerUserIds: user.formerUserIds,
                status: user.status,
                isGhost: user.isGhost,
                updatedAtMs: user.documentUpdatedAt.map { ($0.timeIntervalSince1970 * 1000).rounded() },
                hasName: !user.fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        }

        let projects: [WarningsComputationSnapshot.ProjectSnapshot] = input.projects.map { project in
            WarningsComputationSnapshot.ProjectSnapshot(
                id: project.id,
                jobNumber: project.jobNumber,
                siteName: project.siteName,
                isSmallWorks: project.isSmallWorksDocument
            )
        }

        let bookings: [WarningsComputationSnapshot.OperativeBookingSnapshot] = input.bookings.map { booking in
            WarningsComputationSnapshot.OperativeBookingSnapshot(
                id: booking.id,
                operativeId: booking.operativeId,
                projectId: booking.projectId,
                date: booking.date,
                dayStart: cal.startOfDay(for: booking.date),
                isActiveStatus: CanonicalBusinessEngine.bookingOccupiesDay(booking.status.rawValue) == true,
                paidHours: booking.paidBookedHours(policy: input.payrollTimePolicy),
                scheduleLabel: booking.scheduleLabel(policy: input.payrollTimePolicy),
                clashInterval: OperativeBookingInterval.clashInterval(for: booking, policy: input.payrollTimePolicy),
                timeSlot: booking.timeSlot.rawValue,
                workStart: booking.workStartTime,
                workEnd: booking.workEndTime
            )
        }

        let managerSiteBookings: [WarningsComputationSnapshot.ManagerBookingSnapshot] = input.managerSiteBookings.map { booking in
            let locationKind: WarningsComputationSnapshot.ManagerLocationKind
            switch booking.locationType {
            case .project:
                locationKind = .project
            case .smallWork:
                locationKind = .smallWork
            case .office:
                locationKind = .office
            case .workingFromHome:
                locationKind = .workingFromHome
            case .siteSurvey:
                locationKind = .siteSurvey
            case .custom:
                locationKind = .custom
            }
            return WarningsComputationSnapshot.ManagerBookingSnapshot(
                id: booking.id,
                userId: booking.userId,
                date: booking.date,
                dayStart: cal.startOfDay(for: booking.date),
                isFullDaySlot: booking.timeSlot == .fullDay,
                isBreakRemoved: booking.isBreakRemoved,
                hasCustomClockTimes: {
                    let s = booking.workStartTime?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let e = booking.workEndTime?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return !s.isEmpty && !e.isEmpty
                }(),
                locationKind: locationKind,
                locationId: booking.locationId,
                customLocationName: booking.customLocationName,
                isProjectLikeLocation: booking.locationType == .project || booking.locationType == .smallWork,
                paidHours: booking.paidBookedHours(policy: input.payrollTimePolicy),
                scheduleLabel: booking.scheduleLabel(policy: input.payrollTimePolicy),
                clashInterval: ManagerScheduleInterval.clashInterval(for: booking, policy: input.payrollTimePolicy),
                timeSlot: booking.timeSlot.rawValue,
                workStart: booking.workStartTime,
                workEnd: booking.workEndTime
            )
        }

        // RULEBOOK 1.5.0 §9: the reader's record goes to the rules unchanged (`labourHolidayInput`); the
        // scripts match ids without case (`normalizeDocumentId`), so no id is rewritten here.
        let holidayBookings: [WarningsComputationSnapshot.HolidaySnapshot] = input.holidayBookings.map { booking in
            WarningsComputationSnapshot.HolidaySnapshot(
                id: booking.documentId,
                userId: booking.userId,
                operativeId: booking.operativeIdRaw,
                startDayKey: booking.startDayKey,
                endDayKey: booking.endDayKey,
                isApproved: booking.isApproved,
                timeSlot: booking.timeSlot.rawValue
            )
        }

        let materialItemsForTomorrow: [WarningsComputationSnapshot.MaterialItemSnapshot] = input.materialItemsForTomorrow.map { item in
            WarningsComputationSnapshot.MaterialItemSnapshot(
                projectId: item.projectId,
                dayStart: cal.startOfDay(for: item.date),
                isOrdered: item.status == .ordered,
                id: WorkDocumentKeys.storedId(for: item.id),
                status: item.status.rawValue,
                dayKey: CanonicalBusinessEngine.dayKey(for: item.date, calendar: cal)
            )
        }
        let materialCutOffBookings: [WarningsComputationSnapshot.MaterialCutOffBookingSnapshot] = input.materialCutOffBookings.map { booking in
            WarningsComputationSnapshot.MaterialCutOffBookingSnapshot(
                // RULEBOOK 1.8.0 §1 "Job keys": the job's stored document id (the `materials-{job}-{day}` key web uses).
                projectId: JobKeys.storedJobId(for: booking.projectId),
                status: booking.status.rawValue,
                dayKey: CanonicalBusinessEngine.dayKey(for: booking.date, calendar: cal)
            )
        }
        let materialSendRecords: [WarningsComputationSnapshot.MaterialSendRecordSnapshot] = input.materialSendRecords.map { record in
            WarningsComputationSnapshot.MaterialSendRecordSnapshot(
                requestType: record.requestType.rawValue,
                materialIds: record.lines.map { WorkDocumentKeys.storedId(for: $0.materialId) }
            )
        }

        return WarningsComputationSnapshot(
            operatives: operatives,
            bookings: bookings,
            projects: projects,
            users: users,
            managerSiteBookings: managerSiteBookings,
            holidayBookings: holidayBookings,
            payrollTimePolicy: .init(
                // The scan reads each day from the working-hours state (`payrollPolicy`); this flat figure is only the
                // script's legacy fallback, so 0 when the rulebook did not answer.
                standardPaidHours: CanonicalBusinessEngine.weekdayPaidHours(input.payrollTimePolicy) ?? 0,
                standardDayStart: input.payrollTimePolicy.standardDayStart,
                standardDayEnd: input.payrollTimePolicy.standardDayEnd,
                breakWindowStart: input.payrollTimePolicy.breakWindowStart,
                breakWindowEnd: input.payrollTimePolicy.breakWindowEnd,
                standardUnpaidBreakHours: input.payrollTimePolicy.standardUnpaidBreakHours,
                // RULEBOOK 1.49.0: counts-as through the one reader (`weekendCountsAsHours`), with this policy.
                saturdayCountsAsHours: CanonicalBusinessEngine.weekendCountsAsHours(
                    input.payrollTimePolicy.saturday, policy: input.payrollTimePolicy
                ),
                sundayCountsAsHours: CanonicalBusinessEngine.weekendCountsAsHours(
                    PayrollTimePolicyCatalog.resolvedSundaySettings(from: input.payrollTimePolicy), policy: input.payrollTimePolicy
                )
            ),
            warningDetection: .init(
                detectClashes: input.warningDetection.detectClashes,
                includeWeekendsForUnbookedLabour: input.warningDetection.includeWeekendsForUnbookedLabour,
                excludedUserIdsFromUnbookedWarnings: Set(input.warningDetection.excludedUserIdsFromUnbookedWarnings)
            ),
            coverageStart: cal.startOfDay(for: input.coverageStart),
            coverageEnd: cal.startOfDay(for: input.coverageEnd),
            unbookedCoverageEnd: input.unbookedCoverageEnd.map { cal.startOfDay(for: $0) },
            materialOrderCutOffEnabled: input.materialOrderCutOffEnabled,
            materialCutOffOnSaturday: input.materialCutOffOnSaturday,
            materialCutOffOnSunday: input.materialCutOffOnSunday,
            materialCutOffMinutes: input.materialCutOffMinutes,
            materialCutOffLabel: input.materialCutOffLabel,
            projectsWithTomorrowBookingIds: input.projectsWithTomorrowBookings.map(\.id),
            materialItemsForTomorrow: materialItemsForTomorrow,
            dismissedQualificationKeys: input.dismissedQualificationKeys,
            materialCutOff: input.materialCutOff,
            materialCutOffBookings: materialCutOffBookings,
            materialSendRecords: materialSendRecords,
            clashDayKeys: input.clashDayKeys.map { Set($0) },
            warningScopeJSON: input.warningScopeJSON,
            // RULEBOOK 1.53.0: the working-hours state, never NSNull — the open organisation's, else this scan's
            // policy as one state.
            payrollPolicyStateJSON: (CanonicalBusinessEngine.openOrganizationPayrollPolicyState
                ?? CanonicalBusinessEngine.payrollPolicyJSON(input.payrollTimePolicy)).flatMap {
                try? JSONSerialization.data(withJSONObject: $0)
            },
            weekendCoverage: input.warningDetection.weekendCoverage,
            bankHolidayDayKeys: input.bankHolidayDayKeys ?? OrganizationBankHolidays.dayKeys
        )
    }

    nonisolated private static func keyedByUUID<Row>(_ rows: [Row], id: KeyPath<Row, UUID>) -> [UUID: Row] {
        var map: [UUID: Row] = [:]
        map.reserveCapacity(rows.count)
        for row in rows {
            map[row[keyPath: id]] = row
        }
        return map
    }

    nonisolated private static func keyedByString<Row>(_ rows: [Row], id: KeyPath<Row, String>) -> [String: Row] {
        var map: [String: Row] = [:]
        map.reserveCapacity(rows.count)
        for row in rows {
            map[row[keyPath: id]] = row
        }
        return map
    }

    nonisolated static func generate(_ input: WarningsComputationSnapshot) -> [Warning] {
        generateWithLegacyKeys(input).warnings
    }

    /// The rows, and for each row the key forms older iOS builds saved approvals and dismissals under
    /// (`op-clash-{uuid}-{epoch}-{i}`, `materials-{uuid}-{epoch}`). `WarningResolutionStore` migrates them (D3).
    nonisolated static func generateWithLegacyKeys(
        _ input: WarningsComputationSnapshot
    ) -> (warnings: [Warning], legacyKeys: [String: [String]]) {
        var generated: [Warning] = []
        var legacyKeys: [String: [String]] = [:]
        #if DEBUG
        WarningsStageClock.start()
        #endif
        let cal = CanonicalBusinessEngine.businessCalendar
        let now = Date()
        let coverageStart = cal.startOfDay(for: input.coverageStart)
        let coverageEnd = cal.startOfDay(for: input.coverageEnd)

        // `clashScanDays`: Full week also checks a booked Saturday or Sunday of this week. Without the
        // script's day list the coverage window is used.
        // RULEBOOK 1.53.0: the day before each scanned day is given too, so an overnight booking reaches its morning
        // (the rows are dated on their group's day and kept only for a scanned day).
        let clashDayKeys = input.clashDayKeys
        func scanned(_ day: Date) -> Bool {
            if let clashDayKeys {
                return clashDayKeys.contains(dayKeyString(day, calendar: cal))
            }
            return day >= coverageStart && day <= coverageEnd
        }
        func scannedKey(_ key: String) -> Bool {
            guard let day = CanonicalBusinessEngine.date(fromDayKey: key, calendar: cal) else { return false }
            return scanned(day)
        }
        func isClashDay(_ day: Date) -> Bool {
            if scanned(day) { return true }
            guard let next = cal.date(byAdding: .day, value: 1, to: day) else { return false }
            return scanned(next)
        }
        let activeBookings = input.bookings.filter(\.isActiveStatus)
        let clashBookings = activeBookings.filter { isClashDay($0.dayStart) }
        let clashManagerBookings = input.managerSiteBookings.filter { isClashDay($0.dayStart) }

        let projectById = keyedByUUID(input.projects, id: \.id)
        let operativesById = keyedByUUID(input.operatives, id: \.id)
        let usersById = keyedByString(input.users, id: \.id)
        // RULEBOOK 1.23.0 §5 `CanonicalBusinessEngine` `clashManagerIds(roster)`: active admins and manager-flag people
        // (Medium clashes); everyone else's clashes are operative (High) clashes.
        let clashRosterRows: [[String: Any]] = input.users.map { user in
            var row: [String: Any] = [
                "id": user.id,
                "isActive": user.isActive,
                "isSuperAdmin": user.isSuperAdmin,
                "adminAccess": user.hasAdminAccess,
                "manager": user.isManager,
            ]
            if user.isAdminRole { row["role"] = "admin" }
            return row
        }
        let managerAdminUserIds = Set(RulebookRosterLists.clashManagerIds(clashRosterRows) ?? [])

        let scheduleIndex = WarningsScheduleIndex(calendar: cal)
        // RULEBOOK 1.31.0 §5 `isWarningRowInScope`: a manager's clash and leave-cover rows are those about themselves,
        // their reports or a job they manage (`warningScopeFor`). Nil scope (admins) keeps every row.
        let rowScope = input.warningScope
        func inScope(jobIds: [String], personIds: [String]) -> Bool {
            guard rowScope != nil else { return true }
            return CanonicalBusinessEngine.isWarningRowInScope(rowScope, jobIds: jobIds, personIds: personIds)
        }

        // Owner report 7 Dec: a replaced scan stops between rules (`Task.isCancelled`), freeing the one script context
        // for the newer scan; its partial rows are never published (`WarningsService.performUpdate`).
        #if DEBUG
        WarningsStageClock.mark("setup")
        #endif
        if Task.isCancelled { return (generated, legacyKeys) }
        if let rows = qualificationRows(input, reference: now, dismissedKeys: input.dismissedQualificationKeys) {
            generated.append(contentsOf: rows)
        }

        #if DEBUG
        WarningsStageClock.mark("qualification")
        #endif
        if Task.isCancelled { return (generated, legacyKeys) }
        if let rows = unverifiedRows(input, reference: now) {
            generated.append(contentsOf: rows)
        }

        #if DEBUG
        WarningsStageClock.mark("unverified")
        #endif
        if Task.isCancelled { return (generated, legacyKeys) }
        let bookingPeople = WarningsBookingPeople(users: input.users, operatives: input.operatives)
        #if DEBUG
        WarningsStageClock.mark("bookingPeople")
        #endif
        if input.warningDetection.detectClashes,
           let groups = scheduleIndex.canonicalOperativeClashGroups(
            input,
            operativeBookings: clashBookings,
            managerAdminUserIds: managerAdminUserIds
           ) {
            // `operativeClashGroups` decides the person (`bookingPersonKey`), which bookings overlap, every
            // overlapping pair and the key; manager and admin accounts are left out. Names and timelines stay here.
            // No Swift fallback: when the script does not answer there are no operative clash rows.
            #if DEBUG
            WarningsStageClock.mark("operativeClashScript")
            #endif
            var clusterIndexByPersonDay: [String: Int] = [:]
            for group in groups {
                let sortedCluster = group.bookings
                // A group dated on the extra day before the window is not this scan's.
                guard scannedKey(group.dayKey) else { continue }
                guard inScope(
                    jobIds: sortedCluster.map { JobKeys.storedJobId(for: $0.projectId) },
                    personIds: [group.personKey] + sortedCluster.map { Booking.operativeMatchKey(for: $0.operativeId) }
                ) else { continue }
                let personDay = "\(group.personKey)|\(group.dayKey)"
                let clusterIndex = clusterIndexByPersonDay[personDay, default: 0]
                clusterIndexByPersonDay[personDay] = clusterIndex + 1
                let first = sortedCluster[0].operativeId
                let person = bookingPeople.person(for: first)
                let catalogue = operativesById[first]
                    ?? person?.operativeId.map { Booking.internalOperativeId(for: $0) }.flatMap { operativesById[$0] }
                let account = person?.accountId.flatMap { usersById[$0] }
                let operative = catalogue ?? WarningsComputationSnapshot.OperativeSnapshot(
                    id: first,
                    name: account?.displayName ?? unknownLabourPersonName,
                    emailLowercased: account?.emailLowercased ?? "",
                    isActive: true,
                    qualificationExpiries: []
                )
                // RULEBOOK 1.53.0: dated on the group's own day (an overnight booking ending this morning clashes here).
                let day = CanonicalBusinessEngine.date(fromDayKey: group.dayKey, calendar: cal) ?? sortedCluster[0].dayStart
                let entries = sortedCluster.map { booking in
                    operativeTimelineEntry(booking: booking, project: projectById[booking.projectId])
                }
                let window = WarningTimelineMath.fitWindow(entries: entries)
                let analysis = WarningTimelineMath.analyse(entries: entries, window: window)
                let overlapMin = analysis.minutes
                let (summary, detail) = formatOverlapSummary(minutes: overlapMin)
                let place = WarningTimelineMath.placeWord(entries.count)
                // The key iOS saved before `clashResolutionKey` (D3 migration reads it).
                let legacyKey = "op-clash-\(operative.id.uuidString)-\(day.timeIntervalSince1970)-\(clusterIndex)"
                let resolutionKey = group.resolutionKey.isEmpty ? legacyKey : group.resolutionKey
                if resolutionKey != legacyKey {
                    legacyKeys[resolutionKey, default: []].append(legacyKey)
                }
                generated.append(Warning(
                    resolutionKey: resolutionKey,
                    type: .operativeBookingClash,
                    title: Warning.ClashPersonKind.operative.bookingClashTitle,
                    message: "\(operative.name) is booked in \(place) places on \(formatDay(day)). Approve if it's intentional and it'll be noted on the weekly report.",
                    severity: .high,
                    occurrenceDate: day,
                    operativeClash: Warning.OperativeClashWarningDetails(
                        operativeId: operative.id,
                        operativeName: operative.name,
                        date: day,
                        bookingAId: sortedCluster[0].id,
                        bookingBId: sortedCluster[1].id,
                        entryA: entries[0],
                        entryB: entries[1],
                        overlapMinutes: overlapMin,
                        overlapSummary: summary,
                        overlapDetail: detail,
                        entries: entries,
                        pairs: group.pairs
                    )
                ))
            }
        }

        #if DEBUG
        WarningsStageClock.mark("operativeClash")
        #endif
        if Task.isCancelled { return (generated, legacyKeys) }
        if input.warningDetection.detectClashes {
            func appendManagerClash(_ sortedCluster: [WarningsScheduleIndex.ManagerPersonDayItem], userId: String, resolutionKey: String, dayKey: String) {
                let user = usersById[userId]
                let kind = clashPersonKind(for: user)
                let person = user?.displayName ?? userId
                // RULEBOOK 1.53.0: dated on the group's own day (organisation zone), never its first booking's.
                let day = CanonicalBusinessEngine.date(fromDayKey: dayKey, calendar: cal) ?? sortedCluster[0].date
                let entries = sortedCluster.map { $0.timelineEntry(projectsById: projectById) }
                let window = WarningTimelineMath.fitWindow(entries: entries)
                let analysis = WarningTimelineMath.analyse(entries: entries, window: window)
                let overlapMin = analysis.minutes
                let (summary, detail) = formatOverlapSummary(minutes: overlapMin)
                let place = WarningTimelineMath.placeWord(entries.count)
                let isLocationClash = entries.contains { isOtherLocation($0.locationLabel) }
                generated.append(Warning(
                    resolutionKey: resolutionKey,
                    type: .managerLocationClash,
                    title: kind.bookingClashTitle,
                    message: "\(person) is booked in \(place) places on \(formatDay(day)). Approve if it's intentional and it'll be noted on the weekly report.",
                    severity: .medium,
                    occurrenceDate: day,
                    managerClash: Warning.ManagerClashWarningDetails(
                        userId: userId,
                        personName: person,
                        date: day,
                        bookingAId: sortedCluster[0].bookingId,
                        bookingBId: sortedCluster[1].bookingId,
                        entryA: entries[0],
                        entryB: entries[1],
                        overlapMinutes: overlapMin,
                        overlapSummary: summary,
                        overlapDetail: detail,
                        isLocationClash: isLocationClash,
                        personKind: kind,
                        entries: entries
                    )
                ))
            }

            // `managerClashGroups` decides who each booking belongs to (`personDayItems`, through
            // `resolveBookingPerson`), which bookings overlap, and the resolution key. Web asks the same.
            // No Swift fallback: when the script does not answer there are no manager clash rows.
            if let groups = scheduleIndex.canonicalManagerClashGroups(
                input,
                operativeBookings: clashBookings,
                managerBookings: clashManagerBookings,
                managerAdminUserIds: managerAdminUserIds
            ) {
                for group in groups {
                    guard group.items.count > 1 else { continue }
                    guard group.dayKey.isEmpty || scannedKey(group.dayKey) else { continue }
                    let jobIds: [String] = group.items.compactMap { item in
                        if let booking = item.managerBooking {
                            guard booking.isProjectLikeLocation, let locationId = booking.locationId else { return nil }
                            return JobKeys.storedJobId(for: locationId)
                        }
                        return item.operativeBooking.map { JobKeys.storedJobId(for: $0.projectId) }
                    }
                    guard inScope(jobIds: jobIds, personIds: [group.userId]) else { continue }
                    appendManagerClash(group.items, userId: group.userId, resolutionKey: group.resolutionKey, dayKey: group.dayKey)
                }
            }
        }

        #if DEBUG
        WarningsStageClock.mark("managerClash")
        #endif
        if Task.isCancelled { return (generated, legacyKeys) }
        // Unbooked labour comes only from canonical-business.js. A second loop that
        // treats any booking as a full day would hide a morning gap.
        if let rows = unbookedRows(input, coverageStart: coverageStart, coverageEnd: coverageEnd) {
            generated.append(contentsOf: rows)
        }

        #if DEBUG
        WarningsStageClock.mark("unbooked")
        #endif
        if Task.isCancelled { return (generated, legacyKeys) }
        // Leave clash and half-day cover come only from the script. Swift does not decide
        // which half is open or whether a booking sits inside the leave.
        if let rows = leaveRows(input, coverageStart: coverageStart, coverageEnd: coverageEnd, scope: rowScope) {
            generated.append(contentsOf: rows)
        }

        #if DEBUG
        WarningsStageClock.mark("leave")
        #endif
        if Task.isCancelled { return (generated, legacyKeys) }
        // `materialCutOffWarningRows` decides the clock, tomorrow, the weekend flags and which lines count as ordered.
        if let material = materialCutOffRows(input, now: now) {
            generated.append(contentsOf: material.warnings)
            for (key, legacy) in material.legacyKeys {
                legacyKeys[key, default: []].append(contentsOf: legacy)
            }
        }

        #if DEBUG
        WarningsStageClock.mark("materialCutOff")
        #endif
        return (generated, legacyKeys)
    }

    /// `materialCutOffWarningRows` over tomorrow's bookings, lines and order send records. Nil when the script did not answer.
    nonisolated private static func materialCutOffRows(
        _ input: WarningsComputationSnapshot,
        now: Date
    ) -> (warnings: [Warning], legacyKeys: [String: [String]])? {
        guard input.materialOrderCutOffEnabled else { return ([], [:]) }
        let calendar = CanonicalBusinessEngine.businessCalendar
        let payload: [String: Any] = [
            "now": CanonicalBusinessEngine.isoString(from: now),
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
            "cutOff": input.materialCutOff?.canonicalMap() ?? NSNull(),
            "projects": input.projects.map { project -> [String: Any] in
                ["id": JobKeys.storedJobId(for: project.id), "jobNumber": project.jobNumber, "siteName": project.siteName]
            },
            "bookings": input.materialCutOffBookings.map { booking -> [String: Any] in
                ["projectId": booking.projectId, "status": booking.status, "dayKey": booking.dayKey]
            },
            "materials": input.materialItemsForTomorrow.map { line -> [String: Any] in
                ["id": line.id, "projectId": JobKeys.storedJobId(for: line.projectId), "status": line.status, "dayKey": line.dayKey]
            },
            "sendRecords": input.materialSendRecords.map { record -> [String: Any] in
                ["requestType": record.requestType, "materialIds": record.materialIds]
            },
            // RULEBOOK 1.10.0 §17: a restricted viewer's scope (`warningScopeFor`).
            "scope": input.warningScope ?? NSNull(),
        ]
        guard let rows = CanonicalBusinessEngine.materialCutOffWarningRows(payload) else { return nil }
        let projectById = keyedByUUID(input.projects, id: \.id)
        var legacyKeys: [String: [String]] = [:]
        let warnings: [Warning] = rows.compactMap { row in
            let id = (row["resolutionKey"] as? String) ?? (row["id"] as? String) ?? ""
            guard !id.isEmpty,
                  let message = row["message"] as? String,
                  let dayKey = row["dayKey"] as? String,
                  let date = CanonicalBusinessEngine.date(fromDayKey: dayKey, calendar: calendar),
                  let projectText = row["projectId"] as? String, !projectText.isEmpty else {
                return nil
            }
            let projectId = JobKeys.inAppId(projectText)
            let unordered = (row["unorderedCount"] as? NSNumber)?.intValue ?? 0
            // The key iOS saved before the shared row (`materials-{uuid}-{epoch}`), for the D3 migration.
            let legacyKey = "materials-\(projectId.uuidString)-\(date.timeIntervalSince1970)"
            if legacyKey != id { legacyKeys[id, default: []].append(legacyKey) }
            return Warning(
                resolutionKey: id,
                type: .materialsCutoff,
                title: row["title"] as? String ?? "Material order not placed",
                message: message,
                severity: .low,
                occurrenceDate: date,
                materialsCutoff: Warning.MaterialsCutoffWarningDetails(
                    projectId: projectId,
                    jobNumber: row["jobNumber"] as? String ?? projectById[projectId]?.jobNumber ?? "",
                    siteName: projectById[projectId]?.siteName ?? "",
                    targetDate: date,
                    itemCount: unordered == 0 ? nil : unordered
                )
            )
        }
        return (warnings, legacyKeys)
    }

    nonisolated private static func dayKeyString(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    nonisolated private static func qualificationRows(
        _ input: WarningsComputationSnapshot,
        reference: Date,
        dismissedKeys: Set<String>
    ) -> [Warning]? {
        let calendar = CanonicalBusinessEngine.businessCalendar
        let operatives: [[String: Any]] = input.operatives.map { operative in
            let expiries: [[String: Any]] = operative.qualificationExpiries.map { expiry in
                [
                    "qualificationId": expiry.qualificationId,
                    "name": expiry.qualificationName,
                    "expiryIso": CanonicalBusinessEngine.isoString(from: expiry.expiryDate),
                ]
            }
            // Row id and dismiss key use the stored document id, matching web (`operative.id`).
            let storedId = operative.documentId.isEmpty ? Booking.operativeMatchKey(for: operative.id) : operative.documentId
            return [
                "id": storedId,
                "isActive": operative.isActive,
                "email": operative.emailLowercased,
                "name": operative.name,
                "expiries": expiries,
            ]
        }
        guard let rows = CanonicalBusinessEngine.objectRows(
            function: "qualificationExpiryRows",
            payload: [
                "referenceIso": CanonicalBusinessEngine.isoString(from: reference),
                "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
                "operatives": operatives,
                // RULEBOOK 1.10.0 §17: a restricted viewer's scope (`warningScopeFor`).
                "scope": input.warningScope ?? NSNull(),
            ]
        ) else {
            return nil
        }
        let visible = CanonicalBusinessEngine.withoutDismissedQualificationRows(
            rows,
            dismissedKeys: Array(dismissedKeys)
        ) ?? rows
        return visible.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty,
                  let title = row["title"] as? String,
                  let message = row["message"] as? String,
                  let dayKey = row["dayKey"] as? String,
                  let date = CanonicalBusinessEngine.date(fromDayKey: dayKey, calendar: calendar) else {
                return nil
            }
            let operativeId = row["operativeId"] as? String ?? ""
            let qualificationId = row["qualificationId"] as? String ?? ""
            let daysUntilExpiry = (row["daysUntilExpiry"] as? NSNumber)?.intValue
                ?? (row["daysUntilExpiry"] as? Int)
                ?? 0
            let storedKey = (row["dismissKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let dismissKey = storedKey.isEmpty
                ? (CanonicalBusinessEngine.qualificationDismissKey(
                    operativeId: operativeId,
                    qualificationId: qualificationId,
                    expiryDayKey: dayKey
                ) ?? "")
                : storedKey
            return Warning(
                resolutionKey: id,
                type: .qualificationExpiry,
                title: title,
                message: message,
                severity: .low,
                occurrenceDate: date,
                qualificationExpiry: Warning.QualificationExpiryWarningDetails(
                    operativeId: operativeId,
                    qualificationId: qualificationId,
                    expiryDayKey: dayKey,
                    dismissKey: dismissKey,
                    daysUntilExpiry: daysUntilExpiry
                )
            )
        }
    }

    nonisolated private static func unverifiedRows(_ input: WarningsComputationSnapshot, reference: Date) -> [Warning]? {
        // RULEBOOK 1.53.0 (A5): every operative and person with `isActive`; the rule skips an inactive row or account.
        let operatives: [[String: Any]] = input.operatives.map { operative in
            [
                "id": Booking.operativeMatchKey(for: operative.id),
                "email": operative.emailLowercased,
                "name": operative.name,
                "isActive": operative.isActive,
            ]
        }
        let people: [[String: Any]] = input.users.map { user in
            [
                "email": user.emailLowercased,
                "isActive": user.isActive,
                "passwordSet": user.passwordSet,
                "createdAtIso": CanonicalBusinessEngine.isoString(from: user.createdAt),
                "isOperativeMode": user.isOperativeMode,
                // RULEBOOK 1.34.0 §5: a ghost (an invited one too) is never an unverified account.
                "ghost": user.isGhost,
            ]
        }
        guard let rows = CanonicalBusinessEngine.objectRows(
            function: "unverifiedOperativeRows",
            payload: [
                "referenceIso": CanonicalBusinessEngine.isoString(from: reference),
                "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
                "operatives": operatives,
                "people": people,
                "scope": input.warningScope ?? NSNull(),
            ]
        ) else {
            return nil
        }
        return rows.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty,
                  let message = row["message"] as? String else {
                return nil
            }
            let title = row["title"] as? String ?? "Unverified operative"
            let email = row["email"] as? String
            return Warning(
                resolutionKey: id,
                type: .operativeNotVerified,
                title: title,
                message: message,
                severity: .low,
                operativeEmail: email
            )
        }
    }

    /// The web scan passes the stored ids only. The script skips a row when the account
    /// it kept is in that list. Expanding the list to every alias hides a person the web app still shows.
    nonisolated static func storedExcludedUserIds(_ excluded: Set<String>) -> [String] {
        Array(Set(excluded.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }))
    }

    /// RULEBOOK 1.53.0 §5 (web #331), review of #235: the people of an unbooked-labour scan, one per email, folded by
    /// the rulebook's `rosterPeople` exactly as web's roster (`rosterKeeps`: admin, signed in, newer write, active,
    /// rank, id) — never a Swift pick — and each kept person's `formerIds` = their former ids plus every same-email id
    /// (web `labourPersonFromUser`). The rule matches bookings, leave and exclusions under every id without case.
    /// Each input row carries the person's fields plus `formerIds`, `sameEmailUserIds`, `updatedAtMs` and `hasName`
    /// (roster inputs only, removed from the output). Nil when the script did not answer — the scan then has no rows.
    nonisolated static func unbookedPeopleOnePerEmail(_ people: [[String: Any]]) -> [[String: Any]]? {
        func text(_ value: Any?) -> String {
            (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func flag(_ value: Any?) -> Bool { (value as? Bool) ?? (value as? NSNumber)?.boolValue ?? false }
        func ids(_ value: Any?) -> [String] { ((value as? [Any]) ?? []).compactMap { $0 as? String } }
        let documents: [[String: Any]] = people.map { row in
            let admin = flag(row["isAdmin"]) || flag(row["isSuperAdmin"])
            return [
                "id": text(row["id"]),
                "email": text(row["email"]),
                "passwordSet": flag(row["passwordSet"]),
                "isActive": flag(row["isActive"]),
                "firstName": flag(row["hasName"]) ? "named" : "",
                "admin": admin,
                "listed": admin || flag(row["isManager"]) || flag(row["isOperativeMode"]),
                "updatedAtMs": row["updatedAtMs"] ?? NSNull(),
                "formerUserIds": ids(row["formerIds"]),
                "sameEmailUserIds": ids(row["sameEmailUserIds"]),
            ]
        }
        guard let folded = CanonicalBusinessEngine.rosterPeople(documents) else { return nil }
        var byId: [String: [String: Any]] = [:]
        for row in people where byId[text(row["id"])] == nil { byId[text(row["id"])] = row }
        return folded.people.compactMap { person -> [String: Any]? in
            guard let id = person["id"] as? String, var row = byId[id] else { return nil }
            var seen = Set([id.lowercased()])
            var formerIds: [String] = []
            for other in ids(person["formerUserIds"]) + ids(person["sameEmailUserIds"]) where seen.insert(other.lowercased()).inserted {
                formerIds.append(other)
            }
            row["formerIds"] = formerIds
            for key in ["sameEmailUserIds", "updatedAtMs", "hasName"] { row.removeValue(forKey: key) }
            return row
        }
    }

    /// Whose scope `unbookedLabourRowsOnDay` applies: the viewer's warnings (Book labour, Warnings) or their Daily
    /// Overview team (RULEBOOK 1.33.0 §6).
    enum UnbookedRowsScope {
        case warnings
        case dailyOverview
    }

    /// Daily Overview and Book labour for one London day. Same people, bookings, and stored exclusion ids as the warning scan.
    @MainActor
    static func unbookedLabourRowsOnDay(
        day: Date,
        users: [AppUser],
        operatives: [Operative],
        operativeBookings: [Booking],
        managerBookings: [ManagerSiteBooking],
        holidays: [HolidayBooking],
        policy: OrgPayrollTimePolicy,
        includeWeekends: Bool,
        excludedUserIds: [String],
        weekendCoverage: OrgWeekendCoverage? = nil,
        policyState: [String: Any]? = CanonicalBusinessEngine.openOrganizationPayrollPolicyState,
        scope: UnbookedRowsScope = .warnings,
        bankHolidayDayKeys: [String] = OrganizationBankHolidays.dayKeys
    ) -> [CanonicalUnbookedLabourRow] {
        let calendar = CanonicalBusinessEngine.businessCalendar
        let dayStart = calendar.startOfDay(for: day)
        let dayKey = CanonicalBusinessEngine.dayKey(for: dayStart, calendar: calendar)
        let excluded = Set(excludedUserIds)
        var peopleRows: [[String: Any]] = []
        for user in users {
            var row: [String: Any] = [
                "id": user.id,
                "email": user.email.lowercased(),
                "name": user.fullName.isEmpty ? user.email : user.fullName,
                "isActive": user.isActive,
                "passwordSet": user.passwordSet,
                "isOperativeMode": user.permissions.operativeMode,
                "isManager": user.permissions.manager,
                "isAdmin": user.permissions.adminAccess || user.role == .admin,
                "isSuperAdmin": user.isSuperAdmin,
                "formerIds": user.formerUserIds,
                // RULEBOOK 1.34.0 §5: a ghost operative has no login by design and counts as signed up.
                "ghost": user.isGhost,
            ]
            // `users/{uid}.status`: a pending invitee is not unbooked (the script's `hasFinishedSignup`).
            if let status = user.status { row["status"] = status }
            // RULEBOOK 1.53.0: the roster fold's inputs (`rosterPeople`); same-email ids go into `formerIds`.
            row["sameEmailUserIds"] = user.sameEmailUserIds
            row["updatedAtMs"] = user.documentUpdatedAt.map { ($0.timeIntervalSince1970 * 1000).rounded() as Any } ?? NSNull()
            row["hasName"] = !user.fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            peopleRows.append(row)
        }
        let people = unbookedPeopleOnePerEmail(peopleRows) ?? []
        let operativeRows: [[String: Any]] = operatives.map { operative in
            let foldedName = operative.name.lowercased()
            let foldedEmail = operative.email.lowercased()
            return [
                "id": Booking.operativeMatchKey(for: operative.id),
                "email": operative.email.lowercased(),
                "name": operative.name,
                "isActive": operative.isActive,
                "isPlaceholder": foldedName.contains("placeholder") || foldedEmail.contains("placeholder") || foldedName.contains("initial"),
                "profileWeight": operative.qualifications.count
                    + operative.qualificationCertificateURLs.count
                    + operative.qualificationExpiryDates.count,
            ]
        }
        var bookingRows: [[String: Any]] = []
        for booking in operativeBookings where CanonicalBusinessEngine.bookingOccupiesDay(booking.status.rawValue) == true && calendar.isDate(booking.date, inSameDayAs: dayStart) {
            bookingRows.append([
                "personId": Booking.operativeMatchKey(for: booking.operativeId),
                "dayKey": dayKey,
                "kind": "operative",
                "timeSlot": booking.timeSlot.rawValue,
                "workStart": booking.workStartTime ?? "",
                "workEnd": booking.workEndTime ?? "",
            ])
        }
        for booking in managerBookings where calendar.isDate(booking.date, inSameDayAs: dayStart) {
            bookingRows.append([
                "personId": booking.userId,
                "dayKey": dayKey,
                "kind": "manager",
                "timeSlot": booking.timeSlot.rawValue,
                "workStart": booking.workStartTime ?? "",
                "workEnd": booking.workEndTime ?? "",
            ])
        }
        // RULEBOOK 1.5.0 §9: the reader's stored ids and day keys (`labourHolidayInput`), unchanged.
        let holidayRows: [[String: Any]] = holidays.map { holiday in
            [
                "userId": holiday.userId ?? "",
                "operativeId": holiday.operativeIdRaw ?? "",
                "startDayKey": holiday.startDayKey,
                "endDayKey": holiday.endDayKey,
                "approved": holiday.isApproved,
            ]
        }
        // Review of #235: no paid day from the rulebook → no rows (the screen shows nothing rather than a guess).
        guard let paidDay = CanonicalBusinessEngine.weekdayPaidHours(policy) else { return [] }
        let input = CanonicalUnbookedLabourDayInput(
            timeZone: OrganizationRulebookContext.timeZoneIdentifier,
            dayKey: dayKey,
            includeWeekends: includeWeekends,
            excludedUserIds: storedExcludedUserIds(excluded),
            standardPaidHours: paidDay,
            // RULEBOOK 1.49.0: counts-as through the one reader (`weekendCountsAsHours`), with this policy.
            saturdayCountsAsHours: CanonicalBusinessEngine.weekendCountsAsHours(policy.saturday, policy: policy),
            sundayCountsAsHours: CanonicalBusinessEngine.weekendCountsAsHours(
                PayrollTimePolicyCatalog.resolvedSundaySettings(from: policy), policy: policy
            ),
            standardDayStart: policy.standardDayStart,
            standardDayEnd: policy.standardDayEnd,
            breakWindowStart: policy.breakWindowStart,
            breakWindowEnd: policy.breakWindowEnd,
            people: people.compactMap(unbookedPerson),
            operatives: operativeRows.compactMap(unbookedOperative),
            bookings: bookingRows.compactMap(unbookedBooking),
            holidays: holidayRows.compactMap(unbookedHoliday),
            // RULEBOOK 1.120.0 §5: nobody is unbooked on a bank holiday (Book labour and Daily Overview).
            bankHolidayDayKeys: bankHolidayDayKeys
        )
        // RULEBOOK 1.10.0 §17: a manager's rows are scoped (passed as `scope`): Book labour uses their warning scope
        // (`warningScopeFor`), Daily Overview their team (`dailyOverviewScopeFor`, 1.33.0 §6) — the same people, so
        // the two lists match. RULEBOOK 1.19.0 §5/§6: the day is read under its own working hours (`payrollPolicy`:
        // the organisation's policy state) and a Saturday / Sunday against its "Hours to cover" (`weekendCoverage`).
        guard let encoded = try? JSONEncoder().encode(input),
              var payload = (try? JSONSerialization.jsonObject(with: encoded)) as? [String: Any] else {
            return CanonicalBusinessEngine.unbookedLabourRowsOnDay(input) ?? []
        }
        let rowScope: [String: Any]?
        switch scope {
        case .warnings:
            rowScope = WarningScopeSupport.scope(
                bookings: operativeBookings, managerBookings: managerBookings, users: users, operatives: operatives
            )
        case .dailyOverview:
            rowScope = DailyOverviewScopeSupport.scope(users: users, operatives: operatives)
        }
        if let rowScope {
            payload["scope"] = rowScope
        }
        if let policyState { payload["payrollPolicy"] = policyState }
        if let weekendCoverage { payload["weekendCoverage"] = weekendCoverage.asFirestoreDictionary() }
        // RULEBOOK 1.34.0 §5: `CanonicalUnbookedLabourPerson` has no `ghost` key, so put it back on the encoded people
        // (a ghost operative has no login by design and counts as signed up; the script decides with `LabourPerson.ghost`).
        let ghostIds = Set(people.compactMap { row -> String? in
            (row["ghost"] as? Bool) == true ? unbookedText(row["id"]) : nil
        })
        if !ghostIds.isEmpty, let encodedPeople = payload["people"] as? [[String: Any]] {
            payload["people"] = encodedPeople.map { row in
                var copy = row
                if ghostIds.contains(unbookedText(row["id"])) { copy["ghost"] = true }
                return copy
            }
        }
        guard let raw = CanonicalBusinessEngine.callJSON("unbookedLabourRowsOnDay", arguments: [payload]),
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let rows = try? JSONDecoder().decode([CanonicalUnbookedLabourRow].self, from: data) else { return [] }
        return rows
    }

    nonisolated private static func unbookedText(_ value: Any?) -> String {
        (value as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func unbookedFlag(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        return false
    }

    nonisolated private static func unbookedPerson(_ row: [String: Any]) -> CanonicalUnbookedLabourPerson? {
        let id = unbookedText(row["id"])
        guard !id.isEmpty else { return nil }
        return CanonicalUnbookedLabourPerson(
            id: id,
            email: unbookedText(row["email"]),
            name: unbookedText(row["name"]),
            isActive: unbookedFlag(row["isActive"]),
            passwordSet: unbookedFlag(row["passwordSet"]),
            isOperativeMode: unbookedFlag(row["isOperativeMode"]),
            isManager: unbookedFlag(row["isManager"]),
            isAdmin: unbookedFlag(row["isAdmin"]),
            isSuperAdmin: unbookedFlag(row["isSuperAdmin"]),
            status: {
                let status = unbookedText(row["status"])
                return status.isEmpty ? nil : status
            }(),
            formerIds: (row["formerIds"] as? [String]).flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    nonisolated private static func unbookedOperative(_ row: [String: Any]) -> CanonicalUnbookedLabourOperative? {
        let id = unbookedText(row["id"])
        guard !id.isEmpty else { return nil }
        let weight = (row["profileWeight"] as? NSNumber)?.intValue ?? (row["profileWeight"] as? Int) ?? 0
        return CanonicalUnbookedLabourOperative(
            id: id,
            email: unbookedText(row["email"]),
            name: unbookedText(row["name"]),
            isActive: unbookedFlag(row["isActive"]),
            isPlaceholder: unbookedFlag(row["isPlaceholder"]),
            profileWeight: weight
        )
    }

    nonisolated private static func unbookedBooking(_ row: [String: Any]) -> CanonicalUnbookedLabourBooking? {
        let personId = unbookedText(row["personId"])
        let dayKey = unbookedText(row["dayKey"])
        let kind = unbookedText(row["kind"])
        guard !personId.isEmpty, !dayKey.isEmpty, !kind.isEmpty else { return nil }
        return CanonicalUnbookedLabourBooking(
            personId: personId,
            dayKey: dayKey,
            kind: kind,
            timeSlot: unbookedText(row["timeSlot"]),
            workStart: unbookedText(row["workStart"]),
            workEnd: unbookedText(row["workEnd"])
        )
    }

    nonisolated private static func unbookedHoliday(_ row: [String: Any]) -> CanonicalUnbookedLabourHoliday? {
        let start = unbookedText(row["startDayKey"])
        let end = unbookedText(row["endDayKey"])
        guard !start.isEmpty, !end.isEmpty else { return nil }
        return CanonicalUnbookedLabourHoliday(
            userId: unbookedText(row["userId"]),
            operativeId: unbookedText(row["operativeId"]),
            startDayKey: start,
            endDayKey: end,
            approved: unbookedFlag(row["approved"])
        )
    }

    nonisolated private static func unbookedRows(
        _ input: WarningsComputationSnapshot,
        coverageStart: Date,
        coverageEnd: Date
    ) -> [Warning]? {
        let calendar = CanonicalBusinessEngine.businessCalendar
        let rowEnd = input.unbookedCoverageEnd ?? coverageEnd
        var bookings: [[String: Any]] = []
        for booking in input.bookings where booking.isActiveStatus && booking.dayStart >= coverageStart && booking.dayStart <= rowEnd {
            bookings.append([
                "personId": Booking.operativeMatchKey(for: booking.operativeId),
                "dayKey": dayKeyString(booking.dayStart, calendar: calendar),
                "kind": "operative",
                "timeSlot": booking.timeSlot,
                "workStart": booking.workStart ?? "",
                "workEnd": booking.workEnd ?? "",
            ])
        }
        for booking in input.managerSiteBookings where booking.dayStart >= coverageStart && booking.dayStart <= rowEnd {
            bookings.append([
                "personId": booking.userId,
                "dayKey": dayKeyString(booking.dayStart, calendar: calendar),
                "kind": "manager",
                "timeSlot": booking.timeSlot,
                "workStart": booking.workStart ?? "",
                "workEnd": booking.workEnd ?? "",
            ])
        }
        var peopleRows: [[String: Any]] = []
        for user in input.users {
            var row: [String: Any] = [
                "id": user.id,
                "email": user.emailLowercased,
                "name": user.displayName,
                "isActive": user.isActive,
                "passwordSet": user.passwordSet,
                "isOperativeMode": user.isOperativeMode,
                "isManager": user.isManager,
                "isAdmin": user.hasAdminAccess || user.isAdminRole,
                "isSuperAdmin": user.isSuperAdmin,
                "formerIds": user.formerUserIds,
                // RULEBOOK 1.34.0 §5: a ghost operative has no login by design and counts as signed up.
                "ghost": user.isGhost,
            ]
            // `users/{uid}.status`: a pending invitee is not unbooked (the script's `hasFinishedSignup`).
            if let status = user.status { row["status"] = status }
            // RULEBOOK 1.53.0: the roster fold's inputs (`rosterPeople`); same-email ids go into `formerIds`.
            row["sameEmailUserIds"] = user.sameEmailUserIds
            row["updatedAtMs"] = user.updatedAtMs.map { $0 as Any } ?? NSNull()
            row["hasName"] = user.hasName
            peopleRows.append(row)
        }
        let excludedIds = input.warningDetection.excludedUserIdsFromUnbookedWarnings
        guard let people = unbookedPeopleOnePerEmail(peopleRows) else { return nil }
        let operatives: [[String: Any]] = input.operatives.map { operative in
            [
                "id": Booking.operativeMatchKey(for: operative.id),
                "email": operative.emailLowercased,
                "name": operative.name,
                "isActive": operative.isActive,
                "isPlaceholder": operative.isPlaceholder,
                "profileWeight": operative.profileWeight,
            ]
        }
        let holidays: [[String: Any]] = input.holidayBookings.map { holiday in
            [
                "userId": holiday.userId ?? "",
                "operativeId": holiday.operativeId ?? "",
                "startDayKey": holiday.startDayKey,
                "endDayKey": holiday.endDayKey,
                "approved": holiday.isApproved,
            ]
        }
        let excluded = storedExcludedUserIds(excludedIds)
        guard let rows = CanonicalBusinessEngine.objectRows(
            function: "unbookedLabourRows",
            payload: [
                "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
                "startDayKey": dayKeyString(coverageStart, calendar: calendar),
                "endDayKey": dayKeyString(rowEnd, calendar: calendar),
                "includeWeekends": input.warningDetection.includeWeekendsForUnbookedLabour,
                "excludedUserIds": excluded,
                "standardDayStart": input.payrollTimePolicy.standardDayStart,
                "standardDayEnd": input.payrollTimePolicy.standardDayEnd,
                "breakWindowStart": input.payrollTimePolicy.breakWindowStart,
                "breakWindowEnd": input.payrollTimePolicy.breakWindowEnd,
                "standardPaidHours": input.payrollTimePolicy.standardPaidHours, // already `weekdayPaidHours` (snapshot, ~415)
                "saturdayCountsAsHours": input.payrollTimePolicy.saturdayCountsAsHours,
                "sundayCountsAsHours": input.payrollTimePolicy.sundayCountsAsHours,
                "people": people,
                "operatives": operatives,
                "bookings": bookings,
                "holidays": holidays,
                "scope": input.warningScope ?? NSNull(),
                // RULEBOOK 1.19.0 §5: each day under its own working hours, and the weekend "Hours to cover".
                "payrollPolicy": input.payrollPolicyState ?? NSNull(),
                "weekendCoverage": input.weekendCoverage.map { $0.asFirestoreDictionary() as Any } ?? NSNull(),
                // RULEBOOK 1.120.0 §5: nobody is unbooked on a bank holiday.
                "bankHolidayDayKeys": input.bankHolidayDayKeys,
            ]
        ) else {
            return nil
        }
        return rows.compactMap { row in
            guard let id = row["id"] as? String, !id.isEmpty,
                  let message = row["message"] as? String,
                  let dayKey = row["dayKey"] as? String,
                  let date = CanonicalBusinessEngine.date(fromDayKey: dayKey, calendar: calendar) else {
                return nil
            }
            let name = row["operativeName"] as? String ?? ""
            let personKey = row["personKey"] as? String ?? ""
            let hours = (row["missingHours"] as? NSNumber)?.doubleValue ?? 0
            return Warning(
                resolutionKey: id,
                type: .unbookedLabour,
                title: "Unbooked labour",
                message: message,
                severity: .high,
                occurrenceDate: date,
                unbookedLabour: Warning.UnbookedLabourWarningDetails(
                    date: date,
                    names: ["\(name) (missing \(formatHours(hours))h)"],
                    personKeys: personKey.isEmpty ? [] : [personKey]
                )
            )
        }
    }

    /// `leave_clash` and `leave_cover` rows for approved leave inside the coverage window.
    /// People are one entry per user (that user id, every alias id, and every operative id on the
    /// email) plus a roster operative who has no user account. The script chooses the rows.
    nonisolated private static func leaveRows(
        _ input: WarningsComputationSnapshot,
        coverageStart: Date,
        coverageEnd: Date,
        scope: Any? = nil
    ) -> [Warning]? {
        let calendar = CanonicalBusinessEngine.businessCalendar
        let startKey = dayKeyString(coverageStart, calendar: calendar)
        let endKey = dayKeyString(coverageEnd, calendar: calendar)

        var operativeIdsByEmail: [String: [String]] = [:]
        for operative in input.operatives where !operative.emailLowercased.isEmpty {
            let id = Booking.operativeMatchKey(for: operative.id)
            if operativeIdsByEmail[operative.emailLowercased]?.contains(id) != true {
                operativeIdsByEmail[operative.emailLowercased, default: []].append(id)
            }
        }

        // RULEBOOK 1.53.0 (A3): one leave person per users document, with every other users id they go by
        // (`formerUserIds`, `sameEmailUserIds`) as `aliasUserIds` — no copied rows under the alias ids.
        var people: [CanonicalLeavePerson] = []
        var aliasUserIds: [String: [String]] = [:]
        var claimedEmails = Set<String>()
        for user in input.users {
            let email = user.emailLowercased
            // RULEBOOK 1.102.0 §11 (review of #486, N2; web `leavePeopleFrom`): only people who can be booked
            // (`isBookablePerson`) — a leave-cover row's "Book the AM / PM" opens Book labour, which lists only them.
            // Their email is still claimed, so an Operatives row on it is not listed as a second person. Fails open.
            let bookable = CanonicalBusinessEngine.isBookablePerson(row: CanonicalBusinessEngine.bookablePersonRow(
                email: user.emailLowercased,
                firstName: "",
                surname: "",
                name: user.displayName,
                displayName: user.displayName,
                passwordSet: user.passwordSet,
                status: user.status,
                ghost: user.isGhost,
                isActive: user.isActive
            )) ?? true
            if !bookable {
                if !email.isEmpty { claimedEmails.insert(email) }
                continue
            }
            let operativeIds = email.isEmpty ? [] : (operativeIdsByEmail[email] ?? [])
            people.append(CanonicalLeavePerson(
                personKey: user.id,
                name: user.displayName,
                userId: user.id,
                operativeIds: operativeIds
            ))
            let aliases = (user.formerUserIds + user.sameEmailUserIds).filter { !$0.isEmpty && $0 != user.id }
            if !aliases.isEmpty { aliasUserIds[user.id] = aliases }
            if !email.isEmpty { claimedEmails.insert(email) }
        }
        for operative in input.operatives where !operative.isPlaceholder {
            let email = operative.emailLowercased
            if !email.isEmpty && claimedEmails.contains(email) { continue }
            if !email.isEmpty { claimedEmails.insert(email) }
            let ids = email.isEmpty
                ? [Booking.operativeMatchKey(for: operative.id)]
                : (operativeIdsByEmail[email] ?? [Booking.operativeMatchKey(for: operative.id)])
            people.append(CanonicalLeavePerson(
                personKey: Booking.operativeMatchKey(for: operative.id),
                name: operative.name,
                userId: nil,
                operativeIds: ids
            ))
        }

        let excluded = storedExcludedUserIds(input.warningDetection.excludedUserIdsFromUnbookedWarnings)

        var bookings: [CanonicalLeaveBooking] = []
        for booking in input.bookings where booking.isActiveStatus && booking.dayStart >= coverageStart && booking.dayStart <= coverageEnd {
            bookings.append(CanonicalLeaveBooking(
                id: booking.id.uuidString,
                personId: Booking.operativeMatchKey(for: booking.operativeId),
                kind: "operative",
                dayKey: dayKeyString(booking.dayStart, calendar: calendar),
                timeSlot: booking.timeSlot,
                workStartTime: booking.workStart,
                workEndTime: booking.workEnd,
                label: booking.scheduleLabel
            ))
        }
        for booking in input.managerSiteBookings where booking.dayStart >= coverageStart && booking.dayStart <= coverageEnd {
            bookings.append(CanonicalLeaveBooking(
                id: booking.id.uuidString,
                personId: booking.userId,
                kind: "manager",
                dayKey: dayKeyString(booking.dayStart, calendar: calendar),
                timeSlot: booking.timeSlot,
                workStartTime: booking.workStart,
                workEndTime: booking.workEnd,
                label: booking.scheduleLabel
            ))
        }

        let leave: [CanonicalLeaveRecord] = input.holidayBookings.map { holiday in
            CanonicalLeaveRecord(
                id: holiday.id,
                userId: holiday.userId,
                operativeId: holiday.operativeId,
                startDayKey: holiday.startDayKey,
                endDayKey: holiday.endDayKey,
                timeSlot: holiday.timeSlot,
                approved: holiday.isApproved
            )
        }

        let policy = input.payrollTimePolicy
        let inputPayload = CanonicalLeaveCoverageInput(
            timeZone: OrganizationRulebookContext.timeZoneIdentifier,
            startDayKey: startKey,
            endDayKey: endKey,
            day: CanonicalStandardDayInput(
                standardDayStart: policy.standardDayStart,
                standardDayEnd: policy.standardDayEnd,
                breakWindowStart: policy.breakWindowStart,
                breakWindowEnd: policy.breakWindowEnd
            ),
            includeWeekends: input.warningDetection.includeWeekendsForUnbookedLabour,
            excludedUserIds: excluded,
            people: people,
            leave: leave,
            bookings: bookings,
            // RULEBOOK 1.120.0 §5: a half day on a bank holiday gives no `leave_cover` row.
            bankHolidayDayKeys: input.bankHolidayDayKeys
        )
        // RULEBOOK 1.23.0 §5, §9: each day under its own working hours (`day` = the policy state, `standardDayOn`).
        guard let rows = CanonicalBusinessEngine.leaveCoverageRows(
            inputPayload,
            day: input.payrollPolicyState,
            aliasUserIds: aliasUserIds
        ) else { return nil }
        // RULEBOOK 1.31.0 §5 `isWarningRowInScope`: the person (any id) or a job of a clashing booking.
        var jobOfBooking: [String: String] = [:]
        if scope != nil {
            for booking in input.bookings { jobOfBooking[booking.id.uuidString] = JobKeys.storedJobId(for: booking.projectId) }
            for booking in input.managerSiteBookings where booking.isProjectLikeLocation {
                if let locationId = booking.locationId { jobOfBooking[booking.id.uuidString] = JobKeys.storedJobId(for: locationId) }
            }
        }
        let scopedRows = scope == nil ? rows : rows.filter { row in
            CanonicalBusinessEngine.isWarningRowInScope(
                scope,
                jobIds: row.clashes.compactMap { jobOfBooking[$0.bookingId] },
                personIds: [row.userId, row.operativeId, row.personKey].compactMap { $0 }
            )
        }
        // The same working-hours input the rows were built with (the policy state, else this scan's standard day).
        let windowDay: Any? = input.payrollPolicyState ?? [
            "standardDayStart": policy.standardDayStart,
            "standardDayEnd": policy.standardDayEnd,
            "breakWindowStart": policy.breakWindowStart,
            "breakWindowEnd": policy.breakWindowEnd,
        ]
        return scopedRows.compactMap { row in
            guard let date = CanonicalBusinessEngine.date(fromDayKey: row.dayKey, calendar: calendar) else { return nil }
            let severity: Warning.WarningSeverity = row.kind == "leave_clash" || row.severity == "high" ? .high : .medium
            let ranges = row.missing.map { formatClockRange($0.start, $0.end) }
            let bookingWindow = row.kind == "leave_cover"
                ? CanonicalBusinessEngine.leaveCoverBookingWindow(row, day: windowDay)
                : nil
            return Warning(
                resolutionKey: row.id,
                type: .annualLeave,
                title: row.title,
                message: row.message,
                severity: severity,
                occurrenceDate: date,
                annualLeave: Warning.AnnualLeaveWarningDetails(
                    kind: row.kind,
                    personName: row.personName,
                    missingRanges: ranges,
                    missingHours: row.missingHours,
                    userId: row.userId,
                    operativeId: row.operativeId,
                    personKey: row.personKey,
                    dayKey: row.dayKey,
                    leaveLabel: row.leaveLabel,
                    // RULEBOOK 1.60.0 `leaveCoverBookingWindow`: never across a booking the person already has.
                    gapStart: bookingWindow?.start,
                    gapEnd: bookingWindow?.end
                )
            )
        }
    }

    /// RULEBOOK 1.60.0 (owner report 17 Nov): the day's "Half-day unbooked" rows (`leaveCoverageRows`, kind
    /// `leave_cover`) — the same rows the Warnings scan lists — for Book labour and Daily Overview, in the viewer's
    /// scope (`warningScopeFor` for Book labour, `dailyOverviewScopeFor` for Daily Overview).
    @MainActor
    static func leaveCoverRowsOnDay(
        day: Date,
        users: [AppUser],
        operatives: [Operative],
        operativeBookings: [Booking],
        managerBookings: [ManagerSiteBooking],
        holidays: [HolidayBooking],
        policy: OrgPayrollTimePolicy,
        warningDetection: OrgWarningDetectionSettings,
        scope: UnbookedRowsScope = .warnings
    ) -> [Warning] {
        let calendar = CanonicalBusinessEngine.businessCalendar
        let dayStart = calendar.startOfDay(for: day)
        let input = WarningsComputationInput(
            operatives: operatives,
            bookings: operativeBookings.filter { calendar.isDate($0.date, inSameDayAs: dayStart) },
            projects: [],
            users: users,
            managerSiteBookings: managerBookings.filter { calendar.isDate($0.date, inSameDayAs: dayStart) },
            holidayBookings: holidays,
            payrollTimePolicy: policy,
            warningDetection: warningDetection,
            coverageStart: dayStart,
            coverageEnd: dayStart,
            materialOrderCutOffEnabled: false,
            materialCutOffOnSaturday: false,
            materialCutOffOnSunday: false,
            projectsWithTomorrowBookings: [],
            materialItemsForTomorrow: []
        )
        let snapshot = makeSnapshot(from: input)
        // The same scope as the day's unbooked rows (`unbookedLabourRowsOnDay`): Book labour the viewer's warning scope,
        // Daily Overview their team.
        let rowScope: [String: Any]?
        switch scope {
        case .warnings:
            rowScope = WarningScopeSupport.scope(
                bookings: operativeBookings, managerBookings: managerBookings, users: users, operatives: operatives
            )
        case .dailyOverview:
            rowScope = DailyOverviewScopeSupport.scope(users: users, operatives: operatives)
        }
        let rows = leaveRows(snapshot, coverageStart: dayStart, coverageEnd: dayStart, scope: rowScope) ?? []
        return rows.filter { $0.annualLeave?.kind == "leave_cover" }
    }

    nonisolated private static func formatClockRange(_ start: Int, _ end: Int) -> String {
        func clock(_ minutes: Int) -> String {
            let clamped = max(0, min(minutes, 24 * 60))
            return String(format: "%02d:%02d", clamped / 60, clamped % 60)
        }
        return "\(clock(start))–\(clock(end))"
    }

    nonisolated private static func clashPersonKind(
        for user: WarningsComputationSnapshot.UserSnapshot?
    ) -> Warning.ClashPersonKind {
        guard let user else { return .manager }
        if user.hasAdminAccess || user.isAdminRole || user.isSuperAdmin { return .admin }
        if user.isManager { return .manager }
        return .operative
    }

    nonisolated private static func formatDay(_ day: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        formatter.timeZone = CanonicalBusinessEngine.businessCalendar.timeZone
        return formatter.string(from: day)
    }

    nonisolated private static func isOtherLocation(_ label: String) -> Bool {
        let l = label.lowercased()
        return l.contains("office") || l.contains("working from home") || l.contains("wfh") || l == "site survey"
    }

    nonisolated private static func formatOverlapSummary(minutes: Int) -> (summary: String, detail: String) {
        let dayMinutes = 24 * 60
        if minutes >= dayMinutes - 30 {
            return ("Whole day clash", "Two locations booked at the same time")
        }
        let hours = Double(minutes) / 60.0
        let formattedHours: String
        if abs(hours - hours.rounded()) < 0.05 {
            formattedHours = String(format: "%.0f", hours.rounded())
        } else {
            formattedHours = String(format: "%.1f", hours)
        }
        return ("\(formattedHours)-hour overlap", "Both bookings active during the overlapping period")
    }

    /// Hours as the pay rule gives them (`ScheduleCoverageFormat.hours`: to the hundredth, 7.25 stays "7.25"). The
    /// clash timeline used to snap to the half hour, so a 7.25h booking read "7.5h" here and "7.25h" everywhere else.
    nonisolated static func formatHours(_ h: Double) -> String {
        ScheduleCoverageFormat.hours(h)
    }

    nonisolated fileprivate static func operativeTimelineEntry(
        booking: WarningsComputationSnapshot.OperativeBookingSnapshot,
        project: WarningsComputationSnapshot.ProjectSnapshot?
    ) -> Warning.ClashTimelineEntry {
        let iv = booking.clashInterval ?? (8 * 60, 17 * 60)
        let hStr = formatHours(booking.paidHours)
        return Warning.ClashTimelineEntry(
            bookingId: booking.id,
            managerBookingId: nil,
            jobNumber: project?.jobNumber,
            siteName: project?.siteName,
            isSmallWorks: project?.isSmallWorks ?? false,
            locationLabel: project.map { "\($0.jobNumber) \($0.siteName)" } ?? "Project",
            timeLabel: booking.scheduleLabel,
            startMinutes: iv.0,
            endMinutes: iv.1,
            hoursLabel: "\(hStr)h"
        )
    }

    nonisolated fileprivate static func managerTimelineEntry(
        booking: WarningsComputationSnapshot.ManagerBookingSnapshot,
        projectsById: [UUID: WarningsComputationSnapshot.ProjectSnapshot]
    ) -> Warning.ClashTimelineEntry {
        let iv = booking.clashInterval ?? (8 * 60, 17 * 60)
        let hStr = formatHours(booking.paidHours)
        var jobNumber: String?
        var siteName: String?
        var isSW = false
        switch booking.locationKind {
        case .project, .smallWork:
            if let id = booking.locationId, let p = projectsById[id] {
                jobNumber = p.jobNumber
                siteName = p.siteName
                isSW = p.isSmallWorks
            }
        case .office, .workingFromHome, .siteSurvey, .custom:
            break
        }
        let loc: String
        switch booking.locationKind {
        case .office:
            loc = "Office"
        case .workingFromHome:
            loc = "Working from home"
        case .siteSurvey:
            loc = "Site survey"
        case .custom:
            let n = booking.customLocationName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            loc = n.isEmpty ? "Custom" : n
        case .project, .smallWork:
            loc = jobNumber ?? "Site"
        }
        return Warning.ClashTimelineEntry(
            bookingId: UUID(),
            managerBookingId: booking.id,
            jobNumber: jobNumber,
            siteName: siteName,
            isSmallWorks: isSW,
            locationLabel: loc,
            timeLabel: booking.scheduleLabel,
            startMinutes: iv.0,
            endMinutes: iv.1,
            hoursLabel: booking.isFullDaySlot ? "Full day · \(hStr)h" : "\(hStr)h"
        )
    }
}

private struct WarningsScheduleIndex {
    let calendar: Calendar

    nonisolated init(calendar: Calendar) {
        self.calendar = calendar
    }

    fileprivate struct ManagerPersonDayItem {
        let userId: String
        let date: Date
        let managerBooking: WarningsComputationSnapshot.ManagerBookingSnapshot?
        let operativeBooking: WarningsComputationSnapshot.OperativeBookingSnapshot?
        nonisolated var bookingId: UUID { managerBooking?.id ?? operativeBooking?.id ?? UUID() }
        nonisolated var clashInterval: (Int, Int)? { managerBooking?.clashInterval ?? operativeBooking?.clashInterval }
        nonisolated var pairId: String {
            if let m = managerBooking { return "m-\(m.id.uuidString)" }
            if let o = operativeBooking { return "o-\(o.id.uuidString)" }
            return "unknown-\(userId)-\(date.timeIntervalSince1970)"
        }
        nonisolated var sortKey: String { pairId }

        nonisolated func timelineEntry(projectsById: [UUID: WarningsComputationSnapshot.ProjectSnapshot]) -> Warning.ClashTimelineEntry {
            if let managerBooking {
                return WarningsComputation.managerTimelineEntry(booking: managerBooking, projectsById: projectsById)
            }
            if let operativeBooking {
                let project = projectsById[operativeBooking.projectId]
                return WarningsComputation.operativeTimelineEntry(booking: operativeBooking, project: project)
            }
            return Warning.ClashTimelineEntry(
                bookingId: UUID(),
                managerBookingId: nil,
                jobNumber: nil,
                siteName: nil,
                isSmallWorks: false,
                locationLabel: "Unknown",
                timeLabel: "Unknown",
                startMinutes: 0,
                endMinutes: 0,
                hoursLabel: "0h"
            )
        }
    }

    fileprivate struct CanonicalManagerClash {
        let userId: String
        let items: [ManagerPersonDayItem]
        let resolutionKey: String
        /// RULEBOOK 1.53.0: the group's own organisation day (an overnight booking from the day before clashes here).
        var dayKey: String = ""
    }

    /// `managerClashGroups` over this scan's bookings. Nil when the script did not answer.
    fileprivate nonisolated func canonicalManagerClashGroups(
        _ input: WarningsComputationSnapshot,
        operativeBookings: [WarningsComputationSnapshot.OperativeBookingSnapshot],
        managerBookings: [WarningsComputationSnapshot.ManagerBookingSnapshot],
        managerAdminUserIds: Set<String>
    ) -> [CanonicalManagerClash]? {
        func dayKey(_ date: Date) -> String {
            CanonicalBusinessEngine.dayKeyInOrganizationZone(date) ?? ""
        }
        var payload = clashPayloadBase(input, operativeBookings: operativeBookings, managerAdminUserIds: managerAdminUserIds)
        payload["managerBookings"] = managerBookings.map { booking -> [String: Any] in
            [
                "id": booking.id.uuidString,
                "userId": booking.userId,
                "dayKey": dayKey(booking.dayStart),
                "timeSlot": booking.timeSlot,
                "workStartTime": booking.workStart ?? NSNull(),
                "workEndTime": booking.workEnd ?? NSNull()
            ]
        }
        guard let groups = CanonicalBusinessEngine.managerClashGroups(payload) else { return nil }
        return groups.compactMap { group in
            guard let userId = group["userId"] as? String,
                  let resolutionKey = group["resolutionKey"] as? String,
                  let rows = group["items"] as? [[String: Any]] else { return nil }
            let items: [ManagerPersonDayItem] = rows.compactMap { row in
                guard let kind = row["kind"] as? String, let index = row["index"] as? Int else { return nil }
                if kind == "manager", managerBookings.indices.contains(index) {
                    let booking = managerBookings[index]
                    return ManagerPersonDayItem(userId: userId, date: booking.dayStart, managerBooking: booking, operativeBooking: nil)
                }
                if kind == "operative", operativeBookings.indices.contains(index) {
                    let booking = operativeBookings[index]
                    return ManagerPersonDayItem(userId: userId, date: booking.dayStart, managerBooking: nil, operativeBooking: booking)
                }
                return nil
            }
            return CanonicalManagerClash(userId: userId, items: items, resolutionKey: resolutionKey, dayKey: group["dayKey"] as? String ?? "")
        }
    }

    fileprivate struct CanonicalOperativeClash {
        let personKey: String
        let dayKey: String
        /// The cluster's bookings in booking-id order (`items`).
        let bookings: [WarningsComputationSnapshot.OperativeBookingSnapshot]
        let pairs: [Warning.ClashPair]
        let resolutionKey: String
    }

    /// `operativeClashGroups` over this scan's labour bookings (manager and admin accounts left out).
    /// Nil when the script did not answer.
    fileprivate nonisolated func canonicalOperativeClashGroups(
        _ input: WarningsComputationSnapshot,
        operativeBookings: [WarningsComputationSnapshot.OperativeBookingSnapshot],
        managerAdminUserIds: Set<String>
    ) -> [CanonicalOperativeClash]? {
        let payload = clashPayloadBase(input, operativeBookings: operativeBookings, managerAdminUserIds: managerAdminUserIds)
        guard let groups = CanonicalBusinessEngine.operativeClashGroups(payload) else { return nil }
        return groups.compactMap { group in
            guard let personKey = group["personKey"] as? String,
                  let dayKey = group["dayKey"] as? String,
                  let resolutionKey = group["resolutionKey"] as? String,
                  let rows = group["items"] as? [[String: Any]] else { return nil }
            let bookings: [WarningsComputationSnapshot.OperativeBookingSnapshot] = rows.compactMap { row in
                guard let index = (row["index"] as? NSNumber)?.intValue, operativeBookings.indices.contains(index) else {
                    return nil
                }
                return operativeBookings[index]
            }
            guard bookings.count >= 2 else { return nil }
            let pairRows = group["pairs"] as? [[String: Any]] ?? []
            let pairs: [Warning.ClashPair] = pairRows.compactMap { row in
                guard let a = row["bookingAId"] as? String, let b = row["bookingBId"] as? String else { return nil }
                let key = (row["clashResolutionKey"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                return Warning.ClashPair(bookingAId: a, bookingBId: b, clashResolutionKey: key)
            }
            return CanonicalOperativeClash(
                personKey: personKey,
                dayKey: dayKey,
                bookings: bookings,
                pairs: pairs,
                resolutionKey: resolutionKey
            )
        }
    }

    /// `people`, `day`, `managerIds` and `operativeBookings`: the input `managerClashGroups` and
    /// `operativeClashGroups` share.
    fileprivate nonisolated func clashPayloadBase(
        _ input: WarningsComputationSnapshot,
        operativeBookings: [WarningsComputationSnapshot.OperativeBookingSnapshot],
        managerAdminUserIds: Set<String>
    ) -> [String: Any] {
        func dayKey(_ date: Date) -> String {
            CanonicalBusinessEngine.dayKeyInOrganizationZone(date) ?? ""
        }
        let policy = input.payrollTimePolicy
        let payload: [String: Any] = [
            "managerIds": Array(managerAdminUserIds).sorted(),
            "people": [
                "accounts": input.users.map { user -> [String: Any] in
                    [
                        "id": user.id,
                        "email": user.emailLowercased,
                        "formerIds": user.formerUserIds,
                        "aliasIds": user.sameEmailUserIds
                    ]
                },
                "operatives": input.operatives.map { ["id": Booking.operativeMatchKey(for: $0.id), "email": $0.emailLowercased] }
            ],
            // RULEBOOK 1.23.0 §5: the working-hours state (`standardDayOn` / `bookingStandardDayOn` in
            // `CanonicalBusinessEngine` `operativeClashGroups` / `managerClashGroups`), so each booking's named slot is
            // read under its own day's hours; the one policy only when no state was captured.
            "day": input.payrollPolicyState ?? [
                "standardDayStart": policy.standardDayStart,
                "standardDayEnd": policy.standardDayEnd,
                "breakWindowStart": policy.breakWindowStart,
                "breakWindowEnd": policy.breakWindowEnd
            ],
            "operativeBookings": operativeBookings.map { booking -> [String: Any] in
                [
                    "id": booking.id.uuidString,
                    "operativeId": Booking.operativeMatchKey(for: booking.operativeId),
                    "dayKey": dayKey(booking.dayStart),
                    "timeSlot": booking.timeSlot,
                    "workStartTime": booking.workStart ?? NSNull(),
                    "workEndTime": booking.workEnd ?? NSNull(),
                    "status": booking.isActiveStatus ? "Confirmed" : "Cancelled"
                ]
            }
        ]
        return payload
    }
}

/// Who a booking belongs to while warnings are built, from the rulebook's `bookingPersonKey` and
/// `resolveBookingPerson` (web's clash check asks the same functions). Each distinct id asks the script once.
nonisolated final class WarningsBookingPeople {
    private let input: CanonicalBusinessEngine.CanonicalBookingPersonInput
    #if DEBUG
    /// Tests: false asks the script the way it was asked before 8 Dec (the roster encoded on every call), to compare.
    nonisolated(unsafe) static var holdsInputForTesting = true
    #endif
    /// Owner, 8 Dec (load speed): the roster is handed to the script once, not re-encoded for every person asked.
    private let heldInput: CanonicalBusinessEngine.HeldScriptArgument?
    private let accountIdByFormerId: [String: String]
    private var keys: [UUID: String] = [:]
    private var people: [UUID: CanonicalBusinessEngine.CanonicalResolvedBookingPerson?] = [:]

    init(users: [WarningsComputationSnapshot.UserSnapshot], operatives: [WarningsComputationSnapshot.OperativeSnapshot]) {
        input = CanonicalBusinessEngine.CanonicalBookingPersonInput(
            accounts: users.map {
                CanonicalBusinessEngine.CanonicalBookingPersonAccount(
                    id: $0.id, email: $0.emailLowercased, formerIds: $0.formerUserIds, aliasIds: $0.sameEmailUserIds
                )
            },
            operatives: operatives.map {
                CanonicalBusinessEngine.CanonicalBookingPersonOperative(id: Booking.operativeMatchKey(for: $0.id), email: $0.emailLowercased)
            }
        )
        #if DEBUG
        heldInput = Self.holdsInputForTesting ? CanonicalBusinessEngine.HeldScriptArgument(input) : nil
        #else
        heldInput = CanonicalBusinessEngine.HeldScriptArgument(input)
        #endif
        accountIdByFormerId = CanonicalBusinessEngine.formerIdAliases(
            users.map { CanonicalFormerIdPerson(id: $0.id, formerIds: $0.formerUserIds) }
        ) ?? [:]
    }

    func key(for operativeId: UUID) -> String {
        if let hit = keys[operativeId] { return hit }
        let stored = Booking.operativeMatchKey(for: operativeId)
        // Review of #353: a held call that did not answer falls back to the call with the roster itself.
        let answer = heldInput.flatMap { CanonicalBusinessEngine.bookingPersonKey(stored, held: $0) }
            ?? CanonicalBusinessEngine.bookingPersonKey(stored, input)
        let key = answer ?? "id:\(stored.lowercased())"
        keys[operativeId] = key
        return key
    }

    func person(for operativeId: UUID) -> CanonicalBusinessEngine.CanonicalResolvedBookingPerson? {
        if let hit = people[operativeId] { return hit }
        let stored = Booking.operativeMatchKey(for: operativeId)
        let found = heldInput.flatMap { CanonicalBusinessEngine.resolveBookingPerson(stored, held: $0) }
            ?? CanonicalBusinessEngine.resolveBookingPerson(stored, input)
        people[operativeId] = found
        return found
    }

    func currentAccountId(forStoredUserId id: String) -> String {
        accountIdByFormerId[id] ?? id
    }
}

#if DEBUG
/// Tests only: how long each rule of the last `generateWithLegacyKeys` took (owner, 8 Dec: Warnings load speed).
nonisolated enum WarningsStageClock {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var last = DispatchTime.now().uptimeNanoseconds
    nonisolated(unsafe) private(set) static var stages: [(String, Double)] = []

    static func start() {
        lock.lock(); defer { lock.unlock() }
        stages = []
        last = DispatchTime.now().uptimeNanoseconds
    }

    static func mark(_ name: String) {
        lock.lock(); defer { lock.unlock() }
        let now = DispatchTime.now().uptimeNanoseconds
        stages.append((name, Double(now - last) / 1_000_000))
        last = now
    }

    static var summary: String {
        lock.lock(); defer { lock.unlock() }
        return stages.map { "\($0.0)=\(Int($0.1))ms" }.joined(separator: " ")
    }
}
#endif
