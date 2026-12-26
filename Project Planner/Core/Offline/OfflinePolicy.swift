//
//  OfflinePolicy.swift
//  Project Planner
//
//  docs/RULEBOOK.md §2 "Offline rules". The table (`OFFLINE_ACTIONS` / `offlineAvailability`), its three
//  messages and the "Last updated" label (`offlineLastUpdatedLabel`) come from the packed script. The Swift
//  enums below are only the stable ids. No Firebase, no SwiftUI here.
//

import Foundation

/// What a control may do while the device is offline (RULEBOOK §2).
nonisolated enum OfflineAvailability: String, Sendable, CaseIterable {
    /// Queued on the device and pushed when the connection returns; shows "Pending sync" until confirmed.
    case allowedOffline = "allowed_offline"
    /// Disabled offline with "Connect to the internet to change this".
    case onlineOnly = "online_only"
    /// Shows the last synced data, labelled "Last updated [date/time]"; never recalculated from unsynced changes.
    case readOnlyOffline = "read_only_offline"
}

/// Every action RULEBOOK §2 names. Raw values are stable ids for the Android port.
nonisolated enum OfflineAction: String, Sendable, CaseIterable {
    // Allowed offline
    case createBooking = "booking.create"
    case editBooking = "booking.edit"
    /// RULEBOOK 1.33.0: deleting a labour or manager schedule booking is allowed offline — queued with its tombstone
    /// and replayed through `offlineDeleteReplayDecision`. There is no cancel action any more (bookings are Book /
    /// Edit / Delete only).
    case deleteBooking = "booking.delete"
    /// RULEBOOK 1.33.0: deleting a subcontractor booking stays online only (`bookingDeleteOfflineAction`).
    case deleteSubcontractorBooking = "booking.delete_subcontractor"
    /// RULEBOOK 1.41.0 §5: Replace on a double-booking row (create + delete + tombstone in one batch). 1.86.0: allowed
    /// offline — queued as one item (`OfflineOutboxStore.enqueueReplaceBooking`), replayed through
    /// `offlineReplaceReplayDecision`.
    case replaceBooking = "booking.replace"
    case annualLeaveRequest = "annual_leave.request"
    /// RULEBOOK 1.133.0 §2 (P300): removing your own leave is queued offline (shows "Pending sync", never "removed",
    /// until the server confirms it — `ownLeaveRemoveOutcomeText`).
    case annualLeaveRemoveOwn = "annual_leave.remove_own"
    case ownProfileFields = "profile.own_fields"
    case ownNotificationToggles = "notifications.own_toggles"
    /// RULEBOOK 1.124.0 §2: My Projects / My Small works picks and marking one's own notification read, queued offline.
    case myWorksList = "works.my_list"
    case markNotificationRead = "notifications.mark_read"

    // Online only: organisation settings
    case companyDetails = "settings.company_details"
    case currency = "settings.currency"
    case workingHoursAndOvertime = "settings.working_hours_overtime"
    case warningSettings = "settings.warnings"
    case paymentRuns = "settings.payment_runs"
    case materialOrderCutOff = "settings.material_order_cut_off"
    case scheduleOptions = "settings.schedule_options"

    // Online only: Manage Users
    case userRole = "users.role"
    case userLineManager = "users.line_manager"
    case userEmploymentStatus = "users.employment_status"
    case userPayRate = "users.pay_rate"
    case userExclusions = "users.exclusions"
    case userInactiveFlag = "users.inactive"
    case userInvites = "users.invites"

    // Online only: rows added from rulebook 1.124.0 to 1.131.0 (each its own row of `OFFLINE_ACTIONS`)
    case annualLeaveCancelRequest = "annual_leave.cancel_request"
    case annualLeaveChangeSlot = "annual_leave.change_slot"
    case annualLeaveAdjust = "annual_leave.adjust"
    case annualLeaveBookForOther = "annual_leave.book_for_other"
    /// RULEBOOK 1.137.0 §2 (owner decision 21 Dec, P411): removing someone else's leave (never queued; the person's own
    /// is `annualLeaveRemoveOwn`).
    case annualLeaveRemoveForOther = "annual_leave.remove_for_other"
    case createSubcontractorBooking = "booking.create_subcontractor"
    case createWork = "works.create"
    case editWork = "works.edit"
    case saveWholesaler = "wholesalers.save"
    case deleteWholesaler = "wholesalers.delete"

    // Rows added from rulebook 1.154.0 to 1.158.0: the ids only. Naming one here changes nothing on a screen: a control
    // follows its row only where it asks `isEnabled` / `requireAvailable`, and new checks wait for the owner (F-Q8).
    case overtimeSend = "overtime.send"
    case overtimeWithdraw = "overtime.withdraw"
    case overtimeDecide = "overtime.decide"
    case overtimeReport = "overtime.report"
    case payeClaimSave = "paye_claims.save"
    case payeClaimReview = "paye_claims.review"
    case payeClaimReport = "paye_claims.report"
    case timesheetSave = "timesheets.save"
    case timesheetExport = "timesheets.export"
    case timesheetRevision = "timesheets.revision"
    case weeklyReportGenerate = "weekly_report.generate"
    /// Asked on a job's Deadlines page (it was an unlisted id before 1.155.0, online only then too).
    case saveDeadlines = "deadlines.save"
    case saveTask = "tasks.save"
    case deleteTask = "tasks.delete"
    case jobVisibility = "jobs.visibility"
    case saveJobTypes = "settings.job_types"
    case saveClient = "clients.save"
    case deleteClient = "clients.delete"
    case saveSubcontractor = "subcontractors.save"
    case subcontractorDocuments = "subcontractors.documents"
    case saveQualification = "qualifications.save"
    case qualificationLibrary = "qualifications.library"
    case saveComplianceDocument = "compliance.save"
    case shareComplianceDocument = "compliance.share"
    case complianceZip = "compliance.zip"
    case annualLeaveDefaults = "settings.annual_leave"
    case editUserProfile = "users.edit_profile"
    case createGhost = "users.ghost_create"
    case deleteUser = "users.delete"
    case userSuperAdmin = "users.super_admin"
    /// RULEBOOK 1.157.0 §2: allowed offline, through its own queue (`SiteAuditOfflineStore`), which never asks this table.
    case submitSiteAudit = "site_audit.submit"

    // Online only: approvals
    case annualLeaveApproval = "approvals.annual_leave"
    case timesheetSigning = "approvals.timesheet_signing"
    case clashApproval = "approvals.clash"

    // Online only: account actions
    case signIn = "account.sign_in"
    case passwordChange = "account.password"
    case switchOrganization = "account.switch_organization"

    // Read-only offline
    case dailyOverview = "view.daily_overview"
    case warnings = "view.warnings"
    case weeklyReport = "view.weekly_report"
    case mySchedule = "view.my_schedule"
}

/// Actions the rulebook's `OFFLINE_ACTIONS` does not list. `offlineAvailability` answers online only for an unlisted id
/// (RULEBOOK §2), so these controls are disabled offline and never queued. They are kept apart from `OfflineAction`,
/// whose ids are all rows of the table. If web lists one later, `availability(actionId:)` follows it.
nonisolated enum UnlistedOfflineAction: String, Sendable, CaseIterable {
    case saveMaterialLine = "materials.save_line"
    case deleteMaterialLine = "materials.delete_line"
    case sendMaterialRequest = "materials.send_request"
    /// Moving a booking to another job (point 168): online only on this phone. Other edits can still wait for the signal.
    case moveBookingToJob = "booking.move_to_job"
    /// The VO tracker's reorder (RULEBOOK §22): not in `OFFLINE_ACTIONS`, so online only.
    case renumberVariations = "variations.renumber"
    /// Adding a variation (RULEBOOK 1.168.0 §22, point 47): its number is checked with the server, so online only. An edit
    /// can still wait for the signal.
    case createVariation = "variations.create"
    /// Signing a toolbox talk or RAMS (RULEBOOK §1 `healthSafetySignatureWriteFields`): `allowedOffline` in
    /// `OFFLINE_ACTIONS` from rulebook 1.96.0 (§2), so it is queued offline (Firestore's own write queue +
    /// `PendingToolboxSignatureStore`) and shows "Signed — will sync when online".
    case signToolboxTalk = "health_safety.sign_toolbox_talk"
}

/// A control used while offline whose action is online only (RULEBOOK §2). Final: nothing was queued or written.
nonisolated struct OnlineOnlyActionError: LocalizedError, Sendable {
    let actionId: String
    var errorDescription: String? {
        let message = OfflinePolicy.onlineOnlyMessage
        return message.isEmpty ? "Connect to the internet to change this" : message
    }
}

nonisolated enum OfflinePolicy {
    /// `OFFLINE_PENDING_SYNC_LABEL`.
    static let pendingSyncMessage: String =
        CanonicalBusinessEngine.constant("OFFLINE_PENDING_SYNC_LABEL", as: String.self) ?? ""
    /// `OFFLINE_ONLINE_ONLY_MESSAGE`.
    static let onlineOnlyMessage: String =
        CanonicalBusinessEngine.constant("OFFLINE_ONLINE_ONLY_MESSAGE", as: String.self) ?? ""
    /// `OFFLINE_LAST_UPDATED_PREFIX`.
    static let lastUpdatedPrefix: String =
        CanonicalBusinessEngine.constant("OFFLINE_LAST_UPDATED_PREFIX", as: String.self) ?? ""

    /// `OFFLINE_ACTIONS`: action id → `allowedOffline` / `onlineOnly` / `readOnlyOffline`. Read once.
    private static let table: [String: String] =
        CanonicalBusinessEngine.constant("OFFLINE_ACTIONS", as: [String: String].self) ?? [:]

    /// `offlineAvailability(actionId)`. An id the table does not list is online only, as the script says.
    static func availability(_ action: OfflineAction) -> OfflineAvailability {
        let value = table[action.rawValue]
            ?? (CanonicalBusinessEngine.callJSON("offlineAvailability", arguments: [action.rawValue]) as? String)
        return OfflineAvailability(canonical: value) ?? .onlineOnly
    }

    /// `offlineAvailability(actionId)` for an id `OfflineAction` does not name (an unlisted id is online only).
    static func availability(_ action: UnlistedOfflineAction) -> OfflineAvailability {
        let value = table[action.rawValue]
            ?? (CanonicalBusinessEngine.callJSON("offlineAvailability", arguments: [action.rawValue]) as? String)
        return OfflineAvailability(canonical: value) ?? .onlineOnly
    }

    /// True when the control for an unlisted action is usable now (online, unless the rulebook ever allows it).
    static func isEnabled(_ action: UnlistedOfflineAction, isOnline: Bool) -> Bool {
        isOnline || availability(action) != .onlineOnly
    }

    /// Throws `OnlineOnlyActionError` when the action may not run now. Never queues.
    static func requireAvailable(_ action: UnlistedOfflineAction, isOnline: Bool) throws {
        guard isEnabled(action, isOnline: isOnline) else { throw OnlineOnlyActionError(actionId: action.rawValue) }
    }

    /// The delete action for a booking in `collection` (`bookingDeleteOfflineAction`): `booking.delete` for labour
    /// and manager schedule bookings, `booking.delete_subcontractor` (online only) for anything else.
    static func deleteAction(collection: String) -> OfflineAction {
        OfflineAction(rawValue: CanonicalBusinessEngine.bookingDeleteOfflineAction(collection: collection)) ?? .deleteSubcontractorBooking
    }

    /// True when the control for `action` is usable now.
    static func isEnabled(_ action: OfflineAction, isOnline: Bool) -> Bool {
        isOnline || availability(action) != .onlineOnly
    }

    /// True when an offline change to `action` goes to the outbox instead of the server.
    static func queuesWhileOffline(_ action: OfflineAction, isOnline: Bool) -> Bool {
        !isOnline && availability(action) == .allowedOffline
    }

    /// The message shown next to the control while offline, or nil when none is needed.
    static func offlineMessage(_ action: OfflineAction, isOnline: Bool, lastSyncedAt: Date?) -> String? {
        guard !isOnline else { return nil }
        switch availability(action) {
        case .allowedOffline: return nil
        case .onlineOnly: return onlineOnlyMessage
        case .readOnlyOffline: return lastUpdatedMessage(lastSyncedAt)
        }
    }

    /// `offlineLastUpdatedLabel(iso, timeZone)`: "Last updated 31 Oct 2026, 14:05" in the organisation's
    /// business time zone. Nil before any sync.
    static func lastUpdatedMessage(_ date: Date?) -> String? {
        guard let date else { return nil }
        return CanonicalBusinessEngine.callJSON(
            "offlineLastUpdatedLabel",
            arguments: [CanonicalBusinessEngine.isoString(from: date), OrganizationRulebookContext.timeZoneIdentifier]
        ) as? String
    }
}

extension OfflineAvailability {
    /// The script's camelCase availability (`OFFLINE_AVAILABILITIES`).
    nonisolated init?(canonical value: String?) {
        guard let value else { return nil }
        switch value {
        case "allowedOffline": self = .allowedOffline
        case "onlineOnly": self = .onlineOnly
        case "readOnlyOffline": self = .readOnlyOffline
        default: return nil
        }
    }
}
