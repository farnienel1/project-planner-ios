//
//  AppModels.swift
//  Project Planner
//
//  Created by Assistant on 29/09/2025.
//

import Foundation
import SwiftUI

// MARK: - App Configuration Models

enum ThemePreference: String, CaseIterable, Codable, Sendable {
    case light = "light"
    case dark = "dark"
    case system = "system"
    
    var colorScheme: ColorScheme? {
        switch self {
        case .light: return .light
        case .dark: return .dark
        case .system: return nil
        }
    }

    var displayName: String {
        switch self {
        case .light: return "Light mode"
        case .dark: return "Dark mode"
        case .system: return "System"
        }
    }

    var iconName: String {
        switch self {
        case .light: return "sun.max.fill"
        case .dark: return "moon.fill"
        case .system: return "circle.lefthalf.filled"
        }
    }

    /// Light / Dark only — the modes offered in Settings.
    static var appearanceModes: [ThemePreference] { [.dark, .light] }
}

enum AppColorScheme: String, CaseIterable, Codable, Sendable {
    case blue = "blue"
    case green = "green"
    case yellow = "yellow"
    case pink = "pink"
    
    var displayName: String {
        switch self {
        case .blue: return "Blue"
        case .green: return "Green"
        case .yellow: return "Yellow"
        case .pink: return "Pink"
        }
    }
    
    var color: Color {
        switch self {
        case .blue:
            return Color(red: 0.051, green: 0.404, blue: 0.929) // #0d67ed
        case .green:
            return Color(red: 0.2, green: 0.7, blue: 0.3) // Green
        case .yellow:
            return Color(red: 1.0, green: 0.8, blue: 0.0) // Yellow
        case .pink:
            return Color(red: 1.0, green: 0.4, blue: 0.7) // Pink
        }
    }
}

nonisolated enum UserRole: String, CaseIterable, Codable, Sendable {
    case basic = "basic"
    case admin = "admin"
    case manager = "manager"
    case operative = "operative"
    case viewer = "viewer"
    
    var displayName: String {
        switch self {
        case .basic: return "Basic User"
        case .admin: return "Administrator"
        case .manager: return "Manager"
        case .operative: return "Operative"
        case .viewer: return "Viewer"
        }
    }
    
    var permissions: [Permission] {
        switch self {
        case .basic:
            return [.viewProjects, .viewOperatives, .viewBookings]
        case .manager:
            return [.viewProjects, .editProjects, .viewOperatives, .editOperatives, .viewBookings, .editBookings]
        case .operative:
            return [.viewProjects, .viewBookings]
        case .viewer:
            return [.viewProjects, .viewOperatives, .viewBookings]
        case .admin:
            return Permission.allCases
        }
    }
}

enum EmploymentType: String, CaseIterable, Codable, Identifiable {
    case paye = "paye"
    case selfEmployed = "self_employed"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .paye:
            return "PAYE"
        case .selfEmployed:
            return "Self-Employed"
        }
    }

    /// Script spelling. `selfEmployed` is accepted only through `normalizeEmploymentType`.
    static func fromCanonical(_ raw: String?) -> EmploymentType {
        if let normalized = CanonicalBusinessEngine.normalizeEmploymentType(raw) {
            if normalized == EmploymentType.paye.rawValue { return .paye }
            return .selfEmployed
        }
        return EmploymentType(rawValue: raw ?? "") ?? .selfEmployed
    }
}

nonisolated enum Permission: String, CaseIterable, Sendable {
    case viewProjects = "view_projects"
    case editProjects = "edit_projects"
    case deleteProjects = "delete_projects"
    case viewOperatives = "view_operatives"
    case editOperatives = "edit_operatives"
    case deleteOperatives = "delete_operatives"
    case viewBookings = "view_bookings"
    case editBookings = "edit_bookings"
    case deleteBookings = "delete_bookings"
    case viewManagers = "view_managers"
    case editManagers = "edit_managers"
    case viewReports = "view_reports"
    case manageSettings = "manage_settings"
    
    var displayName: String {
        switch self {
        case .viewProjects: return "View Projects"
        case .editProjects: return "Edit Projects"
        case .deleteProjects: return "Delete Projects"
        case .viewOperatives: return "View Operatives"
        case .editOperatives: return "Edit Operatives"
        case .deleteOperatives: return "Delete Operatives"
        case .viewBookings: return "View Bookings"
        case .editBookings: return "Edit Bookings"
        case .deleteBookings: return "Delete Bookings"
        case .viewManagers: return "View Managers"
        case .editManagers: return "Edit Managers"
        case .viewReports: return "View Reports"
        case .manageSettings: return "Manage Settings"
        }
    }
}

nonisolated struct UserPermissions: Codable, Hashable, Sendable {
    var adminAccess: Bool  // Can add/manage users
    var manager: Bool      // Manager - can schedule operatives, create clients, view warnings, manage tasks
    var operatives: Bool   // Can see operatives list and details on home screen (Operative Management)
    /// Deprecated — skills catalogue removed from the product. Always persisted as false.
    var skills: Bool
    var qualifications: Bool // Manage organisation qualification templates (super admin always; admins and managers when enabled)
    var materials: Bool    // Operative materials visibility/access inside project detail
    var projects: Bool     // Can create and manage projects
    var smallWorks: Bool   // Can create and manage small works
    var operativeMode: Bool // Operative mode - limited view of app
    var annualLeaveSelfBook: Bool // Managers can self-book annual leave without approval
    /// RULEBOOK 1.28.0 §8 `timesheetSelfSign` (Timesheet self-sign): admins only. Stored value; what is in effect is
    /// `effectivePermissions` / `selfManageToggles` (always off for a manager or operative, always on for the Super
    /// Admin). A demoted admin's stored value stays underneath.
    var timesheetSelfSign: Bool
    var weeklyReports: Bool // Managers can access weekly reports
    var dailyOverview: Bool // Managers can access Daily Overview
    var subContractors: Bool // Managers can add/manage sub contractors
    var siteAudit: Bool // Operative can access site audits
    /// Managers: view quote/order history in Wholesalers and on project materials.
    var wholesalersOrderHistory: Bool
    
    init(
        adminAccess: Bool = false,
        manager: Bool = false,
        operatives: Bool = false,
        skills: Bool = false,
        qualifications: Bool = false,
        materials: Bool = false,
        projects: Bool = false,
        smallWorks: Bool = false,
        operativeMode: Bool = false,
        annualLeaveSelfBook: Bool = false,
        timesheetSelfSign: Bool = false,
        weeklyReports: Bool = false,
        dailyOverview: Bool = true,
        subContractors: Bool = false,
        siteAudit: Bool = true,
        wholesalersOrderHistory: Bool = true
    ) {
        self.adminAccess = adminAccess
        self.manager = manager
        self.operatives = operatives
        self.skills = false
        _ = skills
        self.qualifications = qualifications
        self.materials = materials
        self.projects = projects
        self.smallWorks = smallWorks
        self.operativeMode = operativeMode
        self.annualLeaveSelfBook = annualLeaveSelfBook
        self.timesheetSelfSign = timesheetSelfSign
        self.weeklyReports = weeklyReports
        self.dailyOverview = dailyOverview
        self.subContractors = subContractors
        self.siteAudit = siteAudit
        self.wholesalersOrderHistory = wholesalersOrderHistory
    }

    enum CodingKeys: String, CodingKey {
        case adminAccess
        case manager
        case operatives
        case skills
        case qualifications
        case materials
        case projects
        case smallWorks
        case operativeMode
        case annualLeaveSelfBook
        case timesheetSelfSign
        case weeklyReports
        case dailyOverview
        case subContractors
        case siteAudit
        case wholesalersOrderHistory
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        adminAccess = try c.decodeIfPresent(Bool.self, forKey: .adminAccess) ?? false
        manager = try c.decodeIfPresent(Bool.self, forKey: .manager) ?? false
        operatives = try c.decodeIfPresent(Bool.self, forKey: .operatives) ?? false
        _ = try c.decodeIfPresent(Bool.self, forKey: .skills)
        skills = false
        qualifications = try c.decodeIfPresent(Bool.self, forKey: .qualifications) ?? false
        materials = try c.decodeIfPresent(Bool.self, forKey: .materials) ?? false
        projects = try c.decodeIfPresent(Bool.self, forKey: .projects) ?? false
        smallWorks = try c.decodeIfPresent(Bool.self, forKey: .smallWorks) ?? false
        operativeMode = try c.decodeIfPresent(Bool.self, forKey: .operativeMode) ?? false
        annualLeaveSelfBook = try c.decodeIfPresent(Bool.self, forKey: .annualLeaveSelfBook) ?? false
        timesheetSelfSign = try c.decodeIfPresent(Bool.self, forKey: .timesheetSelfSign) ?? false
        weeklyReports = try c.decodeIfPresent(Bool.self, forKey: .weeklyReports) ?? false
        dailyOverview = try c.decodeIfPresent(Bool.self, forKey: .dailyOverview) ?? true
        subContractors = try c.decodeIfPresent(Bool.self, forKey: .subContractors) ?? false
        siteAudit = try c.decodeIfPresent(Bool.self, forKey: .siteAudit) ?? true
        wholesalersOrderHistory = try c.decodeIfPresent(Bool.self, forKey: .wholesalersOrderHistory) ?? true
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(adminAccess, forKey: .adminAccess)
        try c.encode(manager, forKey: .manager)
        try c.encode(operatives, forKey: .operatives)
        try c.encode(false, forKey: .skills)
        try c.encode(qualifications, forKey: .qualifications)
        try c.encode(materials, forKey: .materials)
        try c.encode(projects, forKey: .projects)
        try c.encode(smallWorks, forKey: .smallWorks)
        try c.encode(operativeMode, forKey: .operativeMode)
        try c.encode(annualLeaveSelfBook, forKey: .annualLeaveSelfBook)
        try c.encode(timesheetSelfSign, forKey: .timesheetSelfSign)
        try c.encode(weeklyReports, forKey: .weeklyReports)
        try c.encode(dailyOverview, forKey: .dailyOverview)
        try c.encode(subContractors, forKey: .subContractors)
        try c.encode(siteAudit, forKey: .siteAudit)
        try c.encode(wholesalersOrderHistory, forKey: .wholesalersOrderHistory)
    }
}

struct OperativeDayRateHistoryEntry: Identifiable, Codable, Hashable {
    let id: UUID
    /// Firebase user id when the change came from (or is linked to) an account.
    var userId: String?
    /// Local operative roster id when the change is tracked per-roster-row (including operatives without an app login).
    var operativeId: UUID?
    /// Nil on a "rate cleared" row (`dayRate: null`, RULEBOOK §8): no rate from that day.
    var dayRate: Double?
    var effectiveAt: Date
    var createdAt: Date
    /// `day` or `hourly` (RULEBOOK §8). Nil on old rows, which count as day. `dayRate` holds the hourly figure for hourly rows.
    var payBasis: String? = nil
    /// The Firestore document id, stored case (`parsePayRateHistoryDocuments`). `id` is the stable UUID for it.
    var documentId: String? = nil
    /// `operativeId` as stored (a non-UUID id is kept). `operativeId` is the in-app UUID for it.
    var operativeIdRaw: String? = nil
}

/// Loaded `operativeDayRateHistory` documents bucketed for lookups (a single doc may appear in both maps).
struct OperativeDayRateHistoryCollection: Sendable {
    var byUserId: [String: [OperativeDayRateHistoryEntry]]
    var byOperativeId: [String: [OperativeDayRateHistoryEntry]]

    static let empty = OperativeDayRateHistoryCollection(byUserId: [:], byOperativeId: [:])

    /// Every loaded row once (both maps, de-duplicated by entry id), oldest first. `payRateOnDay` picks the person's.
    var allEntries: [OperativeDayRateHistoryEntry] {
        var seen = Set<UUID>()
        var out: [OperativeDayRateHistoryEntry] = []
        for rows in byUserId.values { for e in rows where seen.insert(e.id).inserted { out.append(e) } }
        for rows in byOperativeId.values { for e in rows where seen.insert(e.id).inserted { out.append(e) } }
        return out.sorted(by: { $0.effectiveAt < $1.effectiveAt })
    }

    /// RULEBOOK 1.36.0 §8: every row under any of the person's users ids and `operatives` rows, ids compared without
    /// case, de-duplicated by entry id, oldest first (web `personRateHistoryIds`).
    func entries(userIds: [String], operativeIds: [String]) -> [OperativeDayRateHistoryEntry] {
        let userKeys = Set(userIds.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        let operativeKeys = Set(operativeIds.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
        var seen = Set<UUID>()
        var out: [OperativeDayRateHistoryEntry] = []
        for (key, rows) in byUserId where userKeys.contains(key.lowercased()) {
            for e in rows where seen.insert(e.id).inserted { out.append(e) }
        }
        for (key, rows) in byOperativeId where operativeKeys.contains(key.lowercased()) {
            for e in rows where seen.insert(e.id).inserted { out.append(e) }
        }
        return out.sorted(by: { $0.effectiveAt < $1.effectiveAt })
    }

    /// Merges history for a linked user account and/or operative roster row, de-duplicated by entry id.
    func mergedEntries(userId: String?, operativeId: UUID?) -> [OperativeDayRateHistoryEntry] {
        var seen = Set<UUID>()
        var out: [OperativeDayRateHistoryEntry] = []
        if let uid = userId {
            for e in byUserId[uid] ?? [] where seen.insert(e.id).inserted {
                out.append(e)
            }
        }
        if let oid = operativeId {
            for e in byOperativeId[oid.uuidString] ?? [] where seen.insert(e.id).inserted {
                out.append(e)
            }
        }
        return out.sorted(by: { $0.effectiveAt < $1.effectiveAt })
    }
}

/// Simulates app navigation and permission checks for another role while signed in as yourself.
/// Firebase rules still use your real user document.
enum RoleTestingPreset: String, CaseIterable, Identifiable {
    case superAdmin
    case admin
    case manager
    case operative
    
    var id: String { rawValue }
    
    var title: String {
        switch self {
        case .superAdmin: return "Super Admin"
        case .admin: return "Admin"
        case .manager: return "Manager"
        case .operative: return "Operative"
        }
    }
    
    var detail: String {
        switch self {
        case .superAdmin:
            return "Org creator–level UI: full access including ownership actions where your real account allows."
        case .admin:
            return "Administrator UI without super-admin-only controls."
        case .manager:
            return "Typical manager: scheduling, clients, qualifications, no user administration."
        case .operative:
            return "Limited operative home, projects/small works, schedule, annual leave — no admin areas."
        }
    }
}

/// `getOrganizationUsers` result. `claimedEmails` is nil when `userEmails` could not be read.
struct OrganizationUserRoster {
    var users: [AppUser]
    var claimedEmails: Set<String>?
    /// Every listed `users` document id that was folded into another because they share an email,
    /// mapped to the id that was kept (web `userIdAliases`, the input of `rosterAliasIdsFor`).
    var userIdAliases: [String: String] = [:]
    /// Ids this organisation lists itself — members map keys, `creatorUserId`, and the signed-in account when it
    /// belongs — that this load read. Their `users` document may name another company, so the live
    /// `organizationId` listener never returns them and must not be the reason they leave the list.
    var anchoredUserIds: Set<String> = []
    /// RULEBOOK 1.31.0 §11: every `users` document read, before the `rosterPeople` email fold. Write builders that
    /// must reach every document of a person (`accountTypeChangeWrites`, `userActiveWrites`, `jobManagerCandidates`,
    /// `lineManagerReports`) read this, never the fold.
    var documents: [AppUser] = []
    /// The memberships of the open company this load read (`users/{uid}/orgMemberships/{orgId}`), by users id: people whose
    /// own company is another one only.
    var memberships: [String: [String: Any]] = [:]
    /// This company's own entries, users documents and email claims, as this load read them.
    var staff = CompanyStaffHere()
}

// MARK: - User roster segments (Manage Users, Managers, Operatives)

/// Tab on the people lists. Who is Active, Inactive, or Pending is `CanonicalBusinessEngine.rosterSegment` after `listedRosterUsers`.
enum UserRosterSegment: Int, CaseIterable, Identifiable, Hashable {
    case active = 0
    case inactive = 1
    case pending = 2
    
    var id: Int { rawValue }
    
    var title: String {
        switch self {
        case .active: return "Active"
        case .inactive: return "Inactive"
        case .pending: return "Pending"
        }
    }

    /// The string `rosterSegment` returns for this tab. It does not decide which people match.
    var canonicalSegment: String {
        switch self {
        case .active: return "active"
        case .inactive: return "inactive"
        case .pending: return "pending"
        }
    }

    init?(canonicalSegment: String) {
        switch canonicalSegment {
        case Self.active.canonicalSegment: self = .active
        case Self.inactive.canonicalSegment: self = .inactive
        case Self.pending.canonicalSegment: self = .pending
        default: return nil
        }
    }
}

// MARK: - App User Model

struct AppUser: Identifiable, Codable, Hashable {
    var id: String
    var email: String
    var organizationId: String
    /// RULEBOOK 1.30.0 §26: `organizationId` exactly as the users document stores it (web `homeOrganizationId`), nil when
    /// the document has none. Readers may fill `organizationId` with the open organisation; this is never filled. The
    /// price work approver must have a users document naming this organisation (`priceWorkApproverCandidates`, rules).
    var storedOrganizationId: String? = nil
    /// True only on a copy read from a `users/{id}` document that names no company (`accountNamesNoCompany` on a roster row of
    /// the Super Admin rules, RULEBOOK §11). A copy kept on this phone, or made from anything else, does not know: false.
    /// Not encoded.
    var accountNamesNoCompany: Bool = false
    var role: UserRole
    var createdAt: Date
    var firstName: String
    var surname: String
    var mobileNumber: String?
    var isActive: Bool
    var passwordSet: Bool
    var permissions: UserPermissions
    var isSuperAdmin: Bool
    var policyAccepted: Bool // GDPR privacy policy acceptance
    var policyAcceptedAt: Date? // When policy was accepted
    var legalPackVersion: String?
    /// For operative accounts: Firebase Auth UID of their line manager (holiday requests route here).
    /// Legacy single manager — use `assignedManagerUserIds` for multiple managers.
    var assignedManagerUserId: String?
    /// Line managers who receive holiday, timesheet, and related notifications.
    var assignedManagerUserIds: [String] = []
    /// Directors/senior staff with no line manager — they self-book annual leave without approval routing.
    var hasNoLineManager: Bool = false
    /// Default day rate for this operative (optional; copied to roster when the operative profile is created).
    var dayRate: Double?
    /// Hourly pay rate. A user save writes this when it is set and does not delete it because a day rate is also set.
    var hourlyRate: Double?
    /// `StaffTradeType.rawValue`, or "Other" with `tradeTypeCustom` for free text.
    var tradeTypePreset: String?
    var tradeTypeCustom: String?
    /// Firebase Storage download URL for profile photo (set from Manage Users).
    var profilePhotoURL: String?
    /// Last time this account had app activity (foreground); updated with merge on `users/{id}`.
    var lastSeenAt: Date?
    /// Employment type controls invoicing visibility.
    var employmentType: EmploymentType
    /// Previous employment type before a scheduled switch (nil when no pending switch).
    var employmentTypeTransitionFrom: EmploymentType?
    /// Calendar day the employment type switch becomes active.
    var employmentTypeEffectiveAt: Date?
    /// When false, this person has no paid allowance. Holiday booking stays available.
    var annualLeaveEnabled: Bool
    /// Paid annual leave allowance for the configured leave year (days; supports half-days via bookings).
    var annualLeaveDaysPerYear: Double
    /// First calendar month of the company leave year (1–12).
    var annualLeaveYearStartMonth: Int
    /// Last calendar month of the company leave year (1–12). May be before start month (e.g. April–March).
    var annualLeaveYearEndMonth: Int
    /// When true, unused allowance from the previous leave year is added to the current year (simple model).
    var annualLeaveCarriesOver: Bool
    /// Pot that replaces days-per-year + carry for the leave year in `annualLeaveYearAllowanceKey`.
    var annualLeaveYearAllowance: Double?
    /// `yearKey` the pot belongs to, for example `2026-01-01`.
    var annualLeaveYearAllowanceKey: String?
    /// When true, schedule feeds into timesheets and payroll sign-off applies. Operatives default on; managers/admins default off.
    var timesheetsEnabled: Bool
    /// Legacy VAT number still on users/{uid} before migration. The live value is users/{uid}/private/taxIds;
    /// read both through `UserStore.loadSensitiveProfile`. Not written or encoded.
    var vatNumber: String?
    /// Legacy UTR still on users/{uid} before migration. See `vatNumber`.
    var utrNumber: String?
    /// Other `users` document ids for this email. The roster shows one row. Bookings stored
    /// on a dropped id still belong to this person.
    var sameEmailUserIds: [String] = []
    /// `users/{uid}.updatedAt`. `rosterPeople` keeps the newer of two same-email documents of equal standing.
    var documentUpdatedAt: Date? = nil
    /// `users/{uid}.name` as stored. Roster classification passes it to the packed script. A user save does not write it.
    var documentName: String = ""
    /// `users/{uid}.displayName` as stored. Roster classification passes it to the packed script. A user save does not write it.
    var documentDisplayName: String = ""
    /// `users/{uid}.formerUserIds` from `parseFormerUserIds`: invite placeholder ids this account replaced.
    /// Bookings stored under one still belong to this person. Append-only in Firestore; a user save does not write it.
    var formerUserIds: [String] = []
    /// RULEBOOK 1.81.0 §11: set while the open organisation's own name (`memberNames`) is laid over `firstName` /
    /// `surname` (`MemberNameOverlay`), with the users document's own name under it. Not written or encoded.
    var orgNameOverlay: OrgNameOverlay? = nil
    /// RULEBOOK 1.88.0 §8, §11: set while the open organisation's own line manager (its `memberLineManagers/{uid}`
    /// record) is laid over the line-manager fields (`OrgLineManagerOverlay`), with the users document's own under it.
    /// Not written or encoded.
    var orgLineManagerOverlay: OrgLineManagerMark? = nil
    /// RULEBOOK 1.189.0 §8: set while the pay fields show what the open company pays somebody whose own company is
    /// another one (`OtherCompanyPay`), with the account's own under it. Not written; the phone's saved copy keeps the
    /// account's.
    var otherCompanyPay: OtherCompanyPayMark? = nil
    /// RULEBOOK 1.195.0 §11: set while the mobile number, photo, trade, start date, leave settings and Timesheets switch
    /// are what the open company keeps of somebody whose own company is another one (`OtherCompanyDetails`), with the
    /// account's own under it. Not written; the phone's saved copy keeps the account's.
    var otherCompanyDetails: OtherCompanyDetailsMark? = nil
    /// `users/{uid}.status` as stored (`pending` until sign-up finishes). `unbookedLabourRows` skips pending users (RULEBOOK §5).
    var status: String? = nil
    /// `users/{uid}.payBasis`: `day` or `hourly` (RULEBOOK §8). A rate save writes exactly one basis.
    var payBasis: String? = nil
    /// `users/{uid}.employmentStartDate` (`YYYY-MM-DD`, read as `parseUserDocument.employmentStartDayKey`): the leave
    /// year joined is pro rata from it (RULEBOOK 1.13.0 §4.4, `proRataLeaveAllowance`). Nil: full allowance.
    var employmentStartDate: String? = nil
    /// `users/{uid}.profilePhotoUpdatedAt`: refreshes a cached avatar when the photo changes (RULEBOOK §12).
    var profilePhotoUpdatedAt: Date? = nil
    /// The stored `operativeMode` flag (`parseUserDocument.operativeModeStored`). `permissions.operativeMode` is the
    /// reader's list value, which ignores a stray flag on an admin; the approval rules and security rules still
    /// read the stored flag (`adminOutsideOperativeMode`, RULEBOOK 1.6.0 §8).
    var operativeModeStored: Bool = false
    /// RULEBOOK 1.23.1 §11: the level fields as stored on `users/{uid}` (`isSuperAdmin`, `adminAccess`, `manager`,
    /// `operativeMode` top level, and `permissions.{key}`), only those present, for `userMissingLevel` (a data fault is
    /// read from the stored document, never a decoded default). Nil when not read from a document.
    var storedLevelFlags: [String: Bool]? = nil
    /// The stored `role` text (nil when missing), with `storedLevelFlags`.
    var storedRoleText: String? = nil
    /// RULEBOOK 1.8.0 (`CanonicalBusinessEngine.parseUserDocument` `annualLeaveDefaultsPending`): some leave fields were missing and the
    /// organisation's `annualLeaveDefaults` were not loaded yet, so the leave figures are the rulebook default.
    /// A save never writes those figures (`FirebaseBackend.userDocumentPayload`).
    var annualLeaveDefaultsPending: Bool = false
    /// True when `parseUserDocument` did not answer and `FirebaseBackend.parseAppUserDocument` built an identity-only
    /// copy (role viewer, no permissions). Such a copy never replaces a profile or roster row the rulebook did read
    /// (`ReaderDiagnostics` records it). Not encoded.
    var parsedWithoutRulebook: Bool = false
    /// True for the placeholder `UserStore` puts on screen at launch before `users/{uid}` has been read (slow or
    /// unreachable Firestore). It carries no stored acceptance, so the legal gate is never decided from it
    /// (`legalGateState`). Not encoded.
    var isProvisional: Bool = false
    /// True when this copy of `users/{uid}` came from this phone's Firestore cache (`metadata.isFromCache`), not a
    /// server snapshot. A cached copy can be older than the server's, so while online the legal gate waits for the
    /// server copy (`legalGateState(isOnline:cacheGraceExpired:)`). Not encoded.
    var readFromLocalCache: Bool = false
    /// RULEBOOK 1.9.0: the `parseUserDocument` `annualLeaveStored` keys (`daysPerYear`, `startMonth`, `endMonth`,
    /// `carriesOver`) the user document stores itself, for `CanonicalBusinessEngine.annualLeavePendingOmitFields`. Not encoded.
    var annualLeaveStoredKeys: [String] = []
    /// RULEBOOK 1.34.0 §11 (`parseUserDocument.ghost`): a ghost operative — bookable, no app login, no email, no phone,
    /// always self-employed. Stored as `users/{uid}.ghost: true`; written only by `ghostCreateWrites` (and the owner's
    /// conversion script). An admin's Give app access keeps it true until the invitation is accepted.
    var isGhost: Bool = false
    /// RULEBOOK 1.34.0 §11 (`parseUserDocument.inviteEmailHint`): the email a converted no-login `operatives` row had,
    /// kept aside for Give app access. Never an email claim; nil for everyone else.
    var inviteEmailHint: String? = nil
    
    init(
        id: String,
        email: String,
        organizationId: String,
        role: UserRole,
        createdAt: Date = Date(),
        firstName: String = "",
        surname: String = "",
        mobileNumber: String? = nil,
        isActive: Bool = true,
        passwordSet: Bool = false,
        permissions: UserPermissions = UserPermissions(),
        isSuperAdmin: Bool = false,
        policyAccepted: Bool = false,
        policyAcceptedAt: Date? = nil,
        legalPackVersion: String? = nil,
        assignedManagerUserId: String? = nil,
        assignedManagerUserIds: [String] = [],
        hasNoLineManager: Bool = false,
        dayRate: Double? = nil,
        hourlyRate: Double? = nil,
        tradeTypePreset: String? = nil,
        tradeTypeCustom: String? = nil,
        profilePhotoURL: String? = nil,
        lastSeenAt: Date? = nil,
        employmentType: EmploymentType = .selfEmployed,
        employmentTypeTransitionFrom: EmploymentType? = nil,
        employmentTypeEffectiveAt: Date? = nil,
        annualLeaveEnabled: Bool = true,
        annualLeaveDaysPerYear: Double = AnnualLeavePolicy.defaultDaysPerYear,
        annualLeaveYearStartMonth: Int = AnnualLeavePolicy.defaultStartMonth,
        annualLeaveYearEndMonth: Int = AnnualLeavePolicy.defaultEndMonth,
        annualLeaveCarriesOver: Bool = AnnualLeavePolicy.defaultCarriesOver,
        annualLeaveYearAllowance: Double? = nil,
        annualLeaveYearAllowanceKey: String? = nil,
        timesheetsEnabled: Bool? = nil,
        vatNumber: String? = nil,
        utrNumber: String? = nil,
        sameEmailUserIds: [String] = [],
        documentName: String = "",
        documentDisplayName: String = ""
    ) {
        self.id = id
        self.email = email
        self.organizationId = organizationId
        self.role = role
        self.createdAt = createdAt
        self.firstName = firstName
        self.surname = surname
        self.mobileNumber = mobileNumber
        self.isActive = isActive
        self.passwordSet = passwordSet
        self.permissions = permissions
        self.isSuperAdmin = isSuperAdmin
        self.policyAccepted = policyAccepted
        self.policyAcceptedAt = policyAcceptedAt
        self.legalPackVersion = legalPackVersion
        self.assignedManagerUserId = assignedManagerUserId
        self.assignedManagerUserIds = assignedManagerUserIds
        self.hasNoLineManager = hasNoLineManager
        self.dayRate = dayRate
        self.hourlyRate = hourlyRate
        self.tradeTypePreset = tradeTypePreset
        self.tradeTypeCustom = tradeTypeCustom
        self.profilePhotoURL = profilePhotoURL
        self.lastSeenAt = lastSeenAt
        self.employmentType = employmentType
        self.employmentTypeTransitionFrom = employmentTypeTransitionFrom
        self.employmentTypeEffectiveAt = employmentTypeEffectiveAt
        self.annualLeaveEnabled = annualLeaveEnabled
        self.annualLeaveDaysPerYear = AnnualLeavePolicy.clampDaysPerYear(annualLeaveDaysPerYear)
        self.annualLeaveYearStartMonth = AnnualLeavePolicy.clampMonth(annualLeaveYearStartMonth)
        self.annualLeaveYearEndMonth = AnnualLeavePolicy.clampMonth(annualLeaveYearEndMonth)
        self.annualLeaveCarriesOver = annualLeaveCarriesOver
        self.annualLeaveYearAllowance = annualLeaveYearAllowance
        self.annualLeaveYearAllowanceKey = annualLeaveYearAllowanceKey
        self.timesheetsEnabled = timesheetsEnabled ?? AppUser.defaultTimesheetsEnabled(for: permissions, employmentType: employmentType)
        self.vatNumber = vatNumber?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.utrNumber = utrNumber?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.sameEmailUserIds = sameEmailUserIds
        self.documentName = documentName
        self.documentDisplayName = documentDisplayName
    }
    
    /// Label the account-delete route writes onto `name` and `displayName`.
    static let deletedUserDisplayName = "Deleted user"

    var fullName: String {
        if firstName.isEmpty && surname.isEmpty {
            return email
        }
        return "\(firstName) \(surname)".trimmingCharacters(in: .whitespaces)
    }

    /// Empty email and the deleted-user name, from `CanonicalBusinessEngine.isAnonymisedDeletedProfile`.
    var isAnonymisedDeletedProfile: Bool {
        CanonicalBusinessEngine.isAnonymisedDeletedProfile(self) == true
    }

    /// `CanonicalBusinessEngine.rosterSegment`. Nil when the script did not run.
    var rosterSegment: UserRosterSegment? {
        guard let raw = GhostRulebook.segment(self) else { return nil }
        return UserRosterSegment(canonicalSegment: raw)
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

extension AppUser {
    private enum CodingKeys: String, CodingKey {
        case id, email, organizationId, role, createdAt, firstName, surname, mobileNumber
        case isActive, passwordSet, permissions, isSuperAdmin, policyAccepted, policyAcceptedAt
        case legalPackVersion, assignedManagerUserId, assignedManagerUserIds, hasNoLineManager
        case dayRate, hourlyRate, tradeTypePreset, tradeTypeCustom, profilePhotoURL, lastSeenAt
        case employmentType, employmentTypeTransitionFrom, employmentTypeEffectiveAt
        case annualLeaveEnabled, annualLeaveDaysPerYear, annualLeaveYearStartMonth, annualLeaveYearEndMonth
        case annualLeaveCarriesOver, annualLeaveYearAllowance, annualLeaveYearAllowanceKey
        case timesheetsEnabled, vatNumber, utrNumber, sameEmailUserIds
        case documentName, documentDisplayName, formerUserIds, documentUpdatedAt
        case status, payBasis, profilePhotoUpdatedAt, operativeModeStored, storedLevelFlags, storedRoleText
        case storedOrganizationId
        case isGhost, inviteEmailHint
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        email = try container.decode(String.self, forKey: .email)
        organizationId = try container.decode(String.self, forKey: .organizationId)
        storedOrganizationId = try container.decodeIfPresent(String.self, forKey: .storedOrganizationId)
        role = try container.decode(UserRole.self, forKey: .role)
        createdAt = try container.decode(Date.self, forKey: .createdAt)
        firstName = try container.decode(String.self, forKey: .firstName)
        surname = try container.decode(String.self, forKey: .surname)
        mobileNumber = try container.decodeIfPresent(String.self, forKey: .mobileNumber)
        isActive = try container.decode(Bool.self, forKey: .isActive)
        passwordSet = try container.decode(Bool.self, forKey: .passwordSet)
        permissions = try container.decode(UserPermissions.self, forKey: .permissions)
        isSuperAdmin = try container.decode(Bool.self, forKey: .isSuperAdmin)
        policyAccepted = try container.decode(Bool.self, forKey: .policyAccepted)
        policyAcceptedAt = try container.decodeIfPresent(Date.self, forKey: .policyAcceptedAt)
        legalPackVersion = try container.decodeIfPresent(String.self, forKey: .legalPackVersion)
        assignedManagerUserId = try container.decodeIfPresent(String.self, forKey: .assignedManagerUserId)
        assignedManagerUserIds = try container.decodeIfPresent([String].self, forKey: .assignedManagerUserIds) ?? []
        hasNoLineManager = try container.decodeIfPresent(Bool.self, forKey: .hasNoLineManager) ?? false
        dayRate = try container.decodeIfPresent(Double.self, forKey: .dayRate)
        hourlyRate = try container.decodeIfPresent(Double.self, forKey: .hourlyRate)
        tradeTypePreset = try container.decodeIfPresent(String.self, forKey: .tradeTypePreset)
        tradeTypeCustom = try container.decodeIfPresent(String.self, forKey: .tradeTypeCustom)
        profilePhotoURL = try container.decodeIfPresent(String.self, forKey: .profilePhotoURL)
        lastSeenAt = try container.decodeIfPresent(Date.self, forKey: .lastSeenAt)
        employmentType = try container.decode(EmploymentType.self, forKey: .employmentType)
        employmentTypeTransitionFrom = try container.decodeIfPresent(EmploymentType.self, forKey: .employmentTypeTransitionFrom)
        employmentTypeEffectiveAt = try container.decodeIfPresent(Date.self, forKey: .employmentTypeEffectiveAt)
        annualLeaveEnabled = try container.decode(Bool.self, forKey: .annualLeaveEnabled)
        annualLeaveDaysPerYear = try container.decode(Double.self, forKey: .annualLeaveDaysPerYear)
        annualLeaveYearStartMonth = try container.decode(Int.self, forKey: .annualLeaveYearStartMonth)
        annualLeaveYearEndMonth = try container.decode(Int.self, forKey: .annualLeaveYearEndMonth)
        annualLeaveCarriesOver = try container.decode(Bool.self, forKey: .annualLeaveCarriesOver)
        annualLeaveYearAllowance = try container.decodeIfPresent(Double.self, forKey: .annualLeaveYearAllowance)
        annualLeaveYearAllowanceKey = try container.decodeIfPresent(String.self, forKey: .annualLeaveYearAllowanceKey)
        timesheetsEnabled = try container.decode(Bool.self, forKey: .timesheetsEnabled)
        vatNumber = try container.decodeIfPresent(String.self, forKey: .vatNumber)
        utrNumber = try container.decodeIfPresent(String.self, forKey: .utrNumber)
        sameEmailUserIds = try container.decodeIfPresent([String].self, forKey: .sameEmailUserIds) ?? []
        documentUpdatedAt = try container.decodeIfPresent(Date.self, forKey: .documentUpdatedAt)
        documentName = try container.decodeIfPresent(String.self, forKey: .documentName) ?? ""
        documentDisplayName = try container.decodeIfPresent(String.self, forKey: .documentDisplayName) ?? ""
        formerUserIds = try container.decodeIfPresent([String].self, forKey: .formerUserIds) ?? []
        status = try container.decodeIfPresent(String.self, forKey: .status)
        payBasis = try container.decodeIfPresent(String.self, forKey: .payBasis)
        profilePhotoUpdatedAt = try container.decodeIfPresent(Date.self, forKey: .profilePhotoUpdatedAt)
        operativeModeStored = try container.decodeIfPresent(Bool.self, forKey: .operativeModeStored) ?? permissions.operativeMode
        storedLevelFlags = try container.decodeIfPresent([String: Bool].self, forKey: .storedLevelFlags)
        storedRoleText = try container.decodeIfPresent(String.self, forKey: .storedRoleText)
        isGhost = try container.decodeIfPresent(Bool.self, forKey: .isGhost) ?? false
        inviteEmailHint = try container.decodeIfPresent(String.self, forKey: .inviteEmailHint)
    }

    func encode(to encoder: Encoder) throws {
        if otherCompanyPay != nil || otherCompanyDetails != nil {
            return try withAccountPay.withAccountDetails.encode(to: encoder)
        }
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(email, forKey: .email)
        try container.encode(organizationId, forKey: .organizationId)
        try container.encodeIfPresent(storedOrganizationId, forKey: .storedOrganizationId)
        try container.encode(role, forKey: .role)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(firstName, forKey: .firstName)
        try container.encode(surname, forKey: .surname)
        try container.encodeIfPresent(mobileNumber, forKey: .mobileNumber)
        try container.encode(isActive, forKey: .isActive)
        try container.encode(passwordSet, forKey: .passwordSet)
        try container.encode(permissions, forKey: .permissions)
        try container.encode(isSuperAdmin, forKey: .isSuperAdmin)
        try container.encode(policyAccepted, forKey: .policyAccepted)
        try container.encodeIfPresent(policyAcceptedAt, forKey: .policyAcceptedAt)
        try container.encodeIfPresent(legalPackVersion, forKey: .legalPackVersion)
        try container.encodeIfPresent(assignedManagerUserId, forKey: .assignedManagerUserId)
        try container.encode(assignedManagerUserIds, forKey: .assignedManagerUserIds)
        try container.encode(hasNoLineManager, forKey: .hasNoLineManager)
        try container.encodeIfPresent(dayRate, forKey: .dayRate)
        try container.encodeIfPresent(hourlyRate, forKey: .hourlyRate)
        try container.encodeIfPresent(tradeTypePreset, forKey: .tradeTypePreset)
        try container.encodeIfPresent(tradeTypeCustom, forKey: .tradeTypeCustom)
        try container.encodeIfPresent(profilePhotoURL, forKey: .profilePhotoURL)
        try container.encodeIfPresent(lastSeenAt, forKey: .lastSeenAt)
        try container.encode(employmentType, forKey: .employmentType)
        try container.encodeIfPresent(employmentTypeTransitionFrom, forKey: .employmentTypeTransitionFrom)
        try container.encodeIfPresent(employmentTypeEffectiveAt, forKey: .employmentTypeEffectiveAt)
        try container.encode(annualLeaveEnabled, forKey: .annualLeaveEnabled)
        try container.encode(annualLeaveDaysPerYear, forKey: .annualLeaveDaysPerYear)
        try container.encode(annualLeaveYearStartMonth, forKey: .annualLeaveYearStartMonth)
        try container.encode(annualLeaveYearEndMonth, forKey: .annualLeaveYearEndMonth)
        try container.encode(annualLeaveCarriesOver, forKey: .annualLeaveCarriesOver)
        try container.encodeIfPresent(annualLeaveYearAllowance, forKey: .annualLeaveYearAllowance)
        try container.encodeIfPresent(annualLeaveYearAllowanceKey, forKey: .annualLeaveYearAllowanceKey)
        try container.encode(timesheetsEnabled, forKey: .timesheetsEnabled)
        // vatNumber / utrNumber are not encoded, so no local cache holds tax identifiers.
        try container.encode(sameEmailUserIds, forKey: .sameEmailUserIds)
        try container.encodeIfPresent(documentUpdatedAt, forKey: .documentUpdatedAt)
        try container.encode(documentName, forKey: .documentName)
        try container.encode(documentDisplayName, forKey: .documentDisplayName)
        try container.encode(formerUserIds, forKey: .formerUserIds)
        try container.encodeIfPresent(status, forKey: .status)
        try container.encodeIfPresent(payBasis, forKey: .payBasis)
        try container.encodeIfPresent(profilePhotoUpdatedAt, forKey: .profilePhotoUpdatedAt)
        try container.encode(operativeModeStored, forKey: .operativeModeStored)
        try container.encodeIfPresent(storedLevelFlags, forKey: .storedLevelFlags)
        try container.encodeIfPresent(storedRoleText, forKey: .storedRoleText)
        try container.encode(isGhost, forKey: .isGhost)
        try container.encodeIfPresent(inviteEmailHint, forKey: .inviteEmailHint)
    }

    /// Timesheets when `timesheetsEnabled` is not stored: the rulebook's `defaultTimesheetsEnabled` (RULEBOOK 1.6.0 §8).
    /// Operatives and self-employed people take part; PAYE managers and admins do not.
    static func defaultTimesheetsEnabled(for permissions: UserPermissions, employmentType: EmploymentType = .paye) -> Bool {
        if let answer = CanonicalBusinessEngine.defaultTimesheetsEnabled(
            operativeMode: permissions.operativeMode,
            employmentType: employmentType.rawValue
        ) {
            return answer
        }
        // The script did not run. No Swift copy of the rule: off until the script answers.
        return false
    }

    /// Whether this account participates in the timesheet workflow (toggle + employment type).
    /// RULEBOOK 1.10.0 §7, §13 `timesheetParticipant(user, day, timeZone)`: the Weekly Report timesheet feed and the
    /// submission reminder recipients. Inactive and anonymised deleted profiles never; else `timesheetsEnabled`, or
    /// self-employed on that day. False when the script did not answer.
    func participatesInTimesheets(on date: Date = Date()) -> Bool {
        let row: [String: Any] = [
            "isActive": isActive,
            "email": email,
            "name": fullName,
            "timesheetsEnabled": timesheetsEnabled,
            "operativeMode": permissions.operativeMode,
            "employmentType": employmentType.rawValue,
            "employmentTypeTransitionFrom": employmentTypeTransitionFrom?.rawValue ?? NSNull(),
            "employmentTypeEffectiveAt": employmentTypeEffectiveAt.map { $0.timeIntervalSince1970 * 1000 } ?? NSNull(),
            // RULEBOOK 1.34.0 §8: a ghost operative never takes part in timesheets.
            "ghost": isGhost,
        ]
        return CanonicalBusinessEngine.callJSON(
            "timesheetParticipant",
            arguments: [row, date.timeIntervalSince1970 * 1000, OrganizationRulebookContext.timeZoneIdentifier]
        ) as? Bool ?? false
    }

    /// Legacy UTR / VAT still on users/{uid}, for `resolveSensitiveProfile` only. Never shown directly.
    var legacySensitiveFields: [String: Any] {
        var fields: [String: Any] = [:]
        if let utrNumber { fields["utrNumber"] = utrNumber }
        if let vatNumber { fields["vatNumber"] = vatNumber }
        return fields
    }

    /// Admin level: super admin, `adminAccess` or the admin role (`permissionLevelOf`). Used for admin-only gates.
    var isRosterAdmin: Bool {
        isSuperAdmin || permissions.adminAccess || role == .admin
    }

    /// RULEBOOK 1.23.0 §11 `CanonicalBusinessEngine.rosterListKind`: the one people list this person is on, by level
    /// (admins; operative mode or the operative role; everyone else — a person with no level flag included — managers).
    /// A `managers` row never moves a person between lists.
    var rosterListKind: RulebookRosterListKind {
        RulebookRosterLists.kind(self)
    }

    var appearsOnAdminsList: Bool { rosterListKind == .admins }

    var appearsOnOperativesList: Bool { rosterListKind == .operatives }

    var appearsOnManagersList: Bool { rosterListKind == .managers }

    /// Roster rows are `users/{id}` documents. An operative or manager record is not one of those.
    var isStoredUserDocument: Bool {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.hasPrefix("directory:")
    }

    /// Employment type on a working day. The day rule is `employmentTypeOnDay` in the canonical script.
    func employmentType(on date: Date) -> EmploymentType {
        guard let raw = CanonicalBusinessEngine.employmentTypeOnDay(
            employmentType: employmentType.rawValue,
            transitionFrom: employmentTypeTransitionFrom?.rawValue,
            effectiveAt: employmentTypeEffectiveAt,
            date: date
        ) else {
            return employmentType
        }
        return EmploymentType.fromCanonical(raw)
    }
}

// MARK: - Organization Models
// `Organization` and `OrganizationDocumentAbbreviation` live in Organization.swift.

nonisolated struct OrganizationSettings: Codable, Hashable, Sendable {
    var allowSelfRegistration: Bool
    var requireEmailVerification: Bool
    var defaultUserRole: UserRole
    var workingHours: WorkingHours
    var holidayCalendar: HolidayCalendar
    /// Shared cross-platform labels (app + web) from `organizations/{orgId}.settings.uiLabels`.
    var uiLabels: OrganizationUILabels
    /// Company-wide defaults for standard day, breaks, and overtime (editable in Organisation settings).
    var payrollTimePolicy: OrgPayrollTimePolicy
    /// Warning detection horizon and unbooked-labour rules.
    var warningDetection: OrgWarningDetectionSettings
    /// Invoicing setup (payment runs + payment dates).
    var invoicing: OrganizationInvoicingSettings
    /// Defaults used only for newly invited manager/operative users.
    var annualLeaveDefaults: OrganizationAnnualLeaveDefaults
    /// Org-wide My Schedule booking options (`organizations/{orgId}.settings.myScheduleOptions`).
    var myScheduleOptions: MyScheduleOptions
    /// Region used for bank holiday calendars (Nager.Date + UK subdivisions).
    var bankHolidayRegionId: String?
    /// ISO 4217 currency code for org-wide money display (e.g. GBP).
    var currencyCode: String?
    /// Company-wide material cut-off (`organizations/{orgId}.settings.materialCutOff`). Nil when that map is absent.
    var materialCutOff: OrgMaterialCutOff?
    
    nonisolated init(
        allowSelfRegistration: Bool = true,
        requireEmailVerification: Bool = true,
        defaultUserRole: UserRole = .basic,
        workingHours: WorkingHours = WorkingHours(),
        holidayCalendar: HolidayCalendar = HolidayCalendar(),
        uiLabels: OrganizationUILabels = OrganizationUILabels(),
        payrollTimePolicy: OrgPayrollTimePolicy = .default,
        warningDetection: OrgWarningDetectionSettings = .default,
        invoicing: OrganizationInvoicingSettings = .default,
        annualLeaveDefaults: OrganizationAnnualLeaveDefaults = .default,
        myScheduleOptions: MyScheduleOptions = MyScheduleOptions(),
        bankHolidayRegionId: String? = "GB-ENG-WLS",
        currencyCode: String? = "GBP",
        materialCutOff: OrgMaterialCutOff? = nil
    ) {
        self.allowSelfRegistration = allowSelfRegistration
        self.requireEmailVerification = requireEmailVerification
        self.defaultUserRole = defaultUserRole
        self.workingHours = workingHours
        self.holidayCalendar = holidayCalendar
        self.uiLabels = uiLabels
        self.payrollTimePolicy = payrollTimePolicy
        self.warningDetection = warningDetection
        self.invoicing = invoicing
        self.annualLeaveDefaults = annualLeaveDefaults
        self.myScheduleOptions = myScheduleOptions
        self.bankHolidayRegionId = bankHolidayRegionId
        self.currencyCode = currencyCode
        self.materialCutOff = materialCutOff
    }

    nonisolated enum CodingKeys: String, CodingKey {
        case allowSelfRegistration, requireEmailVerification, defaultUserRole, workingHours, holidayCalendar
        case uiLabels
        case payrollTimePolicy
        case warningDetection
        case invoicing
        case annualLeaveDefaults
        case myScheduleOptions
        case bankHolidayRegionId
        case currencyCode
        case materialCutOff
    }

    nonisolated init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        allowSelfRegistration = try c.decodeIfPresent(Bool.self, forKey: .allowSelfRegistration) ?? true
        requireEmailVerification = try c.decodeIfPresent(Bool.self, forKey: .requireEmailVerification) ?? true
        defaultUserRole = try c.decodeIfPresent(UserRole.self, forKey: .defaultUserRole) ?? .basic
        workingHours = try c.decodeIfPresent(WorkingHours.self, forKey: .workingHours) ?? WorkingHours()
        holidayCalendar = try c.decodeIfPresent(HolidayCalendar.self, forKey: .holidayCalendar) ?? HolidayCalendar()
        uiLabels = try c.decodeIfPresent(OrganizationUILabels.self, forKey: .uiLabels) ?? OrganizationUILabels()
        payrollTimePolicy = try c.decodeIfPresent(OrgPayrollTimePolicy.self, forKey: .payrollTimePolicy) ?? .default
        warningDetection = try c.decodeIfPresent(OrgWarningDetectionSettings.self, forKey: .warningDetection) ?? .default
        invoicing = try c.decodeIfPresent(OrganizationInvoicingSettings.self, forKey: .invoicing) ?? .default
        annualLeaveDefaults = try c.decodeIfPresent(OrganizationAnnualLeaveDefaults.self, forKey: .annualLeaveDefaults) ?? .default
        myScheduleOptions = try c.decodeIfPresent(MyScheduleOptions.self, forKey: .myScheduleOptions) ?? MyScheduleOptions()
        bankHolidayRegionId = try c.decodeIfPresent(String.self, forKey: .bankHolidayRegionId)
        currencyCode = try c.decodeIfPresent(String.self, forKey: .currencyCode)
        materialCutOff = try c.decodeIfPresent(OrgMaterialCutOff.self, forKey: .materialCutOff)
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(allowSelfRegistration, forKey: .allowSelfRegistration)
        try c.encode(requireEmailVerification, forKey: .requireEmailVerification)
        try c.encode(defaultUserRole, forKey: .defaultUserRole)
        try c.encode(workingHours, forKey: .workingHours)
        try c.encode(holidayCalendar, forKey: .holidayCalendar)
        try c.encode(uiLabels, forKey: .uiLabels)
        try c.encode(payrollTimePolicy, forKey: .payrollTimePolicy)
        try c.encode(warningDetection, forKey: .warningDetection)
        try c.encode(invoicing, forKey: .invoicing)
        try c.encode(annualLeaveDefaults, forKey: .annualLeaveDefaults)
        try c.encode(myScheduleOptions, forKey: .myScheduleOptions)
        try c.encodeIfPresent(bankHolidayRegionId, forKey: .bankHolidayRegionId)
        try c.encodeIfPresent(currencyCode, forKey: .currencyCode)
        try c.encodeIfPresent(materialCutOff, forKey: .materialCutOff)
    }
}

/// Company-wide material order cut-off. A user’s notification prefs are a copy, not the source.
nonisolated struct OrgMaterialCutOff: Codable, Hashable, Sendable {
    var materialOrderCutOff: Bool
    var materialCutOffHour: Int
    var materialCutOffMinute: Int
    var materialCutOffOnSaturday: Bool
    var materialCutOffOnSunday: Bool

    func applied(to settings: NotificationSettings) -> NotificationSettings {
        var copy = settings
        copy.materialOrderCutOff = materialOrderCutOff
        copy.materialCutOffHour = materialCutOffHour
        copy.materialCutOffMinute = materialCutOffMinute
        copy.materialCutOffOnSaturday = materialCutOffOnSaturday
        copy.materialCutOffOnSunday = materialCutOffOnSunday
        return copy
    }

    func canonicalMap() -> [String: Any] {
        [
            "materialOrderCutOff": materialOrderCutOff,
            "materialCutOffHour": materialCutOffHour,
            "materialCutOffMinute": materialCutOffMinute,
            "materialCutOffOnSaturday": materialCutOffOnSaturday,
            "materialCutOffOnSunday": materialCutOffOnSunday,
        ]
    }

    var canonicalClock: CanonicalBusinessEngine.CanonicalMaterialCutOffClock {
        CanonicalBusinessEngine.CanonicalMaterialCutOffClock(
            materialOrderCutOff: materialOrderCutOff,
            materialCutOffHour: materialCutOffHour,
            materialCutOffMinute: materialCutOffMinute,
            materialCutOffOnSaturday: materialCutOffOnSaturday,
            materialCutOffOnSunday: materialCutOffOnSunday
        )
    }

    /// Script write map. Nil when the script did not answer.
    func asFirestoreDictionary() -> [String: Any]? {
        CanonicalBusinessEngine.materialCutOffToFirestore(canonicalClock)
    }

    /// Live organisation map, or the script default when that map is absent. Nil when the organisation is not loaded or the script did not answer.
    static func resolve(
        stored: OrgMaterialCutOff?,
        organizationLoaded: Bool
    ) -> CanonicalBusinessEngine.CanonicalMaterialCutOffClock? {
        guard organizationLoaded else { return nil }
        if let stored {
            return CanonicalBusinessEngine.resolveMaterialCutOffClock([
                "organizationMaterialCutOff": stored.canonicalMap(),
            ])
        }
        return CanonicalBusinessEngine.resolveMaterialCutOffClock([:])
    }

    /// RULEBOOK §4.7 `materialCutOffClockMinutes(resolveMaterialCutOffClock(...))`: minutes after organisation-zone
    /// midnight of the open organisation's cut-off (a missing hour is 16:00; a saved 15:30 stays 15:30). Nil when the
    /// organisation is not loaded or the script did not answer.
    static func clockMinutes(stored: OrgMaterialCutOff?, organizationLoaded: Bool) -> Int? {
        resolve(stored: stored, organizationLoaded: organizationLoaded)
            .flatMap { CanonicalBusinessEngine.materialCutOffClockMinutes($0) }
    }

    /// `formatMaterialCutOffClock` for the open organisation's clock ("16:00"). Nil as `clockMinutes`.
    static func clockLabel(stored: OrgMaterialCutOff?, organizationLoaded: Bool) -> String? {
        resolve(stored: stored, organizationLoaded: organizationLoaded)
            .flatMap { CanonicalBusinessEngine.formatMaterialCutOffClock($0) }
    }

    /// Minutes after organisation-zone midnight of `date` (§1: one business time zone, never the phone's).
    static func organizationMinuteOfDay(_ date: Date) -> Int {
        let parts = OrganizationRulebookContext.calendar.dateComponents([.hour, .minute], from: date)
        return (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
    }

    static func fromFirestore(_ data: [String: Any]) -> OrgMaterialCutOff? {
        guard let clock = CanonicalBusinessEngine.parseMaterialCutOff(data) else { return nil }
        return OrgMaterialCutOff(
            materialOrderCutOff: clock.materialOrderCutOff,
            materialCutOffHour: clock.materialCutOffHour,
            materialCutOffMinute: clock.materialCutOffMinute,
            materialCutOffOnSaturday: clock.materialCutOffOnSaturday,
            materialCutOffOnSunday: clock.materialCutOffOnSunday
        )
    }
}

nonisolated struct OrganizationAnnualLeaveDefaults: Codable, Hashable, Sendable {
    var daysPerYear: Double
    var startMonth: Int
    var endMonth: Int
    var carriesOver: Bool
    /// `annualLeaveDefaults.maxCarryOverDays` (RULEBOOK 1.13.0 §4.4, `parseMaxCarryOverDays`): nil = no cap.
    var maxCarryOverDays: Double? = nil

    nonisolated static let `default` = OrganizationAnnualLeaveDefaults(
        daysPerYear: AnnualLeavePolicy.defaultDaysPerYear,
        startMonth: AnnualLeavePolicy.defaultStartMonth,
        endMonth: AnnualLeavePolicy.defaultEndMonth,
        carriesOver: AnnualLeavePolicy.defaultCarriesOver
    )

    init(daysPerYear: Double, startMonth: Int, endMonth: Int, carriesOver: Bool, maxCarryOverDays: Double? = nil) {
        self.daysPerYear = AnnualLeavePolicy.clampDaysPerYear(daysPerYear)
        self.startMonth = AnnualLeavePolicy.clampMonth(startMonth)
        self.endMonth = AnnualLeavePolicy.clampMonth(endMonth)
        self.carriesOver = carriesOver
        self.maxCarryOverDays = maxCarryOverDays
    }

    /// The whole `annualLeaveDefaults` map as saved (RULEBOOK 1.13.0 §4.4): every key, `maxCarryOverDays` included
    /// (null = no cap), so a save never drops the cap.
    var firestoreMap: [String: Any] {
        [
            "daysPerYear": daysPerYear,
            "startMonth": startMonth,
            "endMonth": endMonth,
            "carriesOver": carriesOver,
            "maxCarryOverDays": maxCarryOverDays.map { $0 as Any } ?? NSNull(),
        ]
    }
}

nonisolated enum PaymentRunConfigurationMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case dateRanges = "date_ranges"
    case recurringTimeframe = "recurring_timeframe"

    var id: String { rawValue }
}

nonisolated enum PaymentDateConfigurationMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case specificDates = "specific_dates"
    case recurringDate = "recurring_date"

    var id: String { rawValue }
}

nonisolated enum RecurringPaymentDay: String, CaseIterable, Codable, Identifiable, Sendable {
    case monday
    case tuesday
    case wednesday
    case thursday
    case friday
    case saturday
    case sunday

    var id: String { rawValue }

    var title: String {
        rawValue.prefix(1).uppercased() + rawValue.dropFirst()
    }
}

nonisolated struct PaymentRunDateRange: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var startDay: Int
    var endDay: Int

    init(id: UUID = UUID(), startDay: Int, endDay: Int) {
        self.id = id
        self.startDay = Self.clampDay(startDay)
        self.endDay = Self.clampDay(endDay)
    }

    /// Point 108 (26 Dec): a run whose days are not set (0 to 0, as web `parsePaymentRunDateRanges`): it covers no day.
    /// Only the Payment runs screen makes one; it is never stored.
    static var unset: PaymentRunDateRange {
        var range = PaymentRunDateRange(startDay: 1, endDay: 1)
        range.startDay = 0
        range.endDay = 0
        return range
    }

    /// Both days are chosen.
    var isSet: Bool { startDay >= 1 && endDay >= 1 }

    static func clampDay(_ day: Int) -> Int {
        min(max(day, 1), 31)
    }

    static func defaultEndDay(for startDay: Int) -> Int {
        let start = clampDay(startDay)
        return start == 31 ? 1 : start + 1
    }

    func contains(day: Int) -> Bool {
        guard isSet else { return false }
        let d = Self.clampDay(day)
        if startDay <= endDay {
            return (startDay...endDay).contains(d)
        }
        return (startDay...31).contains(d) || (1...endDay).contains(d)
    }
}

nonisolated struct OrganizationInvoicingSettings: Codable, Hashable, Sendable {
    var paymentRunMode: PaymentRunConfigurationMode
    var paymentDateMode: PaymentDateConfigurationMode
    var paymentRunDateRanges: [PaymentRunDateRange]
    var paymentDates: [Int]
    /// Optional admin note shown to users on the invoicing page.
    var noteToUsers: String
    var recurringPaymentRunSummary: String
    var recurringRunStartDay: RecurringPaymentDay
    var recurringRunEndDay: RecurringPaymentDay
    var recurringPaymentDay: RecurringPaymentDay
    /// `invoicing.timesheetSubmission`. Nil when the document has no list; the script then uses its defaults.
    var timesheetSubmission: [CanonicalBusinessEngine.CanonicalTimesheetSubmissionEntry]? = nil
    /// Earlier payment-run windows. A save merges this through `paymentRunHistoryAfterChange`.
    var paymentRunHistory: [CanonicalBusinessEngine.CanonicalPaymentRunHistoryWindow] = []
    /// RULEBOOK 1.78.0 §4.5: `invoicing.lineManagerReminderDaysBeforePayday` read through `parseLineManagerReminderDays`
    /// (1–3; nil until read). Saved with `lineManagerReminderWriteFields` by the screen's main Save.
    var lineManagerReminderDaysBeforePayday: Int? = nil

    nonisolated init(
        paymentRunMode: PaymentRunConfigurationMode,
        paymentDateMode: PaymentDateConfigurationMode,
        paymentRunDateRanges: [PaymentRunDateRange],
        paymentDates: [Int],
        noteToUsers: String,
        recurringPaymentRunSummary: String,
        recurringRunStartDay: RecurringPaymentDay,
        recurringRunEndDay: RecurringPaymentDay,
        recurringPaymentDay: RecurringPaymentDay,
        timesheetSubmission: [CanonicalBusinessEngine.CanonicalTimesheetSubmissionEntry]? = nil,
        paymentRunHistory: [CanonicalBusinessEngine.CanonicalPaymentRunHistoryWindow] = []
    ) {
        self.paymentRunMode = paymentRunMode
        self.paymentDateMode = paymentDateMode
        self.paymentRunDateRanges = paymentRunDateRanges
        self.paymentDates = paymentDates
        self.noteToUsers = noteToUsers
        self.recurringPaymentRunSummary = recurringPaymentRunSummary
        self.recurringRunStartDay = recurringRunStartDay
        self.recurringRunEndDay = recurringRunEndDay
        self.recurringPaymentDay = recurringPaymentDay
        self.timesheetSubmission = timesheetSubmission
        self.paymentRunHistory = paymentRunHistory
    }

    nonisolated static let `default` = OrganizationInvoicingSettings(
        paymentRunMode: .dateRanges,
        paymentDateMode: .specificDates,
        paymentRunDateRanges: [
            PaymentRunDateRange(startDay: 1, endDay: 15),
            PaymentRunDateRange(startDay: 16, endDay: 31),
        ],
        paymentDates: [18],
        noteToUsers: "",
        recurringPaymentRunSummary: "In arrears: Monday to Sunday (previous week)",
        recurringRunStartDay: .monday,
        recurringRunEndDay: .sunday,
        recurringPaymentDay: .friday
    )

    var normalizedRanges: [PaymentRunDateRange] {
        let trimmed = Array(paymentRunDateRanges.prefix(2))
        if trimmed.isEmpty {
            return [
                PaymentRunDateRange(startDay: 1, endDay: 15),
                PaymentRunDateRange(startDay: 16, endDay: 31),
            ]
        }
        return trimmed
    }

    var normalizedPaymentDates: [Int] {
        let deduped = paymentDates
            .map { PaymentRunDateRange.clampDay($0) }
            .reduce(into: [Int]()) { partial, day in
                if !partial.contains(day) { partial.append(day) }
            }
        return Array(deduped.prefix(2))
    }

    var normalizedUserNote: String {
        noteToUsers.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func fullMonthCoverageWarning() -> String? {
        guard paymentRunMode == .dateRanges else { return nil }
        let ranges = normalizedRanges
        for day in 1...31 {
            if ranges.contains(where: { $0.contains(day: day) }) == false {
                return "Payment run date ranges must cover the full month (days 1 to 31)."
            }
        }
        return nil
    }

    /// True when two (or more) payment-run ranges claim the same calendar day.
    func paymentRunRangesOverlapWarning() -> String? {
        guard paymentRunMode == .dateRanges else { return nil }
        let ranges = normalizedRanges
        guard ranges.count > 1 else { return nil }
        for day in 1...31 {
            let hits = ranges.filter { $0.contains(day: day) }.count
            if hits > 1 {
                return "Payment run dates are overlapping, please cover the full month without overlapping dates."
            }
        }
        return nil
    }

    var recurringRunDisplaySummary: String {
        "In arrears: \(recurringRunStartDay.title) to \(recurringRunEndDay.title) (of the previous week)"
    }

    mutating func refreshRecurringSummaryFromDays() {
        recurringPaymentRunSummary = recurringRunDisplaySummary
    }

    /// Payload for `invoicingToFirestore` / `validateInvoicingSettings`. Days are not rewritten here.
    func canonicalInvoicingSettings() -> CanonicalBusinessEngine.CanonicalInvoicingSettings {
        CanonicalBusinessEngine.CanonicalInvoicingSettings(
            paymentRunMode: paymentRunMode.rawValue,
            paymentDateMode: paymentDateMode.rawValue,
            recurringRunStartDay: recurringRunStartDay.rawValue,
            recurringRunEndDay: recurringRunEndDay.rawValue,
            recurringPaymentDay: recurringPaymentDay.rawValue,
            paymentRunDateRanges: paymentRunDateRanges.map {
                CanonicalBusinessEngine.CanonicalPaymentRunRange(startDay: $0.startDay, endDay: $0.endDay)
            },
            paymentDates: paymentDates.map(String.init),
            noteToUsers: noteToUsers,
            timesheetSubmission: timesheetSubmission ?? [],
            paymentRunHistory: paymentRunHistory
        )
    }

    func paymentRunWindow() -> CanonicalBusinessEngine.CanonicalTimesheetPaymentRunWindow {
        CanonicalBusinessEngine.CanonicalTimesheetPaymentRunWindow(
            paymentRunMode: paymentRunMode.rawValue,
            ranges: paymentRunDateRanges.map {
                CanonicalBusinessEngine.CanonicalPaymentRunRange(startDay: $0.startDay, endDay: $0.endDay)
            },
            recurringRunStartDay: recurringRunStartDay.rawValue,
            recurringRunEndDay: recurringRunEndDay.rawValue
        )
    }

    nonisolated enum InvoicingCodingKeys: String, CodingKey {
        case paymentRunMode, paymentDateMode, paymentRunDateRanges, paymentDates, noteToUsers
        case recurringPaymentRunSummary, recurringRunStartDay, recurringRunEndDay, recurringPaymentDay
        case timesheetSubmission, paymentRunHistory, lineManagerReminderDaysBeforePayday
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: InvoicingCodingKeys.self)
        paymentRunMode = try container.decode(PaymentRunConfigurationMode.self, forKey: .paymentRunMode)
        paymentDateMode = try container.decode(PaymentDateConfigurationMode.self, forKey: .paymentDateMode)
        paymentRunDateRanges = try container.decode([PaymentRunDateRange].self, forKey: .paymentRunDateRanges)
        paymentDates = try container.decode([Int].self, forKey: .paymentDates)
        noteToUsers = try container.decode(String.self, forKey: .noteToUsers)
        recurringPaymentRunSummary = try container.decode(String.self, forKey: .recurringPaymentRunSummary)
        recurringRunStartDay = try container.decode(RecurringPaymentDay.self, forKey: .recurringRunStartDay)
        recurringRunEndDay = try container.decode(RecurringPaymentDay.self, forKey: .recurringRunEndDay)
        recurringPaymentDay = try container.decode(RecurringPaymentDay.self, forKey: .recurringPaymentDay)
        timesheetSubmission = try container.decodeIfPresent(
            [CanonicalBusinessEngine.CanonicalTimesheetSubmissionEntry].self,
            forKey: .timesheetSubmission
        )
        paymentRunHistory = try container.decodeIfPresent(
            [CanonicalBusinessEngine.CanonicalPaymentRunHistoryWindow].self,
            forKey: .paymentRunHistory
        ) ?? []
        lineManagerReminderDaysBeforePayday = try container.decodeIfPresent(Int.self, forKey: .lineManagerReminderDaysBeforePayday)
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: InvoicingCodingKeys.self)
        try container.encode(paymentRunMode, forKey: .paymentRunMode)
        try container.encode(paymentDateMode, forKey: .paymentDateMode)
        try container.encode(paymentRunDateRanges, forKey: .paymentRunDateRanges)
        try container.encode(paymentDates, forKey: .paymentDates)
        try container.encode(noteToUsers, forKey: .noteToUsers)
        try container.encode(recurringPaymentRunSummary, forKey: .recurringPaymentRunSummary)
        try container.encode(recurringRunStartDay, forKey: .recurringRunStartDay)
        try container.encode(recurringRunEndDay, forKey: .recurringRunEndDay)
        try container.encode(recurringPaymentDay, forKey: .recurringPaymentDay)
        try container.encodeIfPresent(timesheetSubmission, forKey: .timesheetSubmission)
        try container.encode(paymentRunHistory, forKey: .paymentRunHistory)
        try container.encodeIfPresent(lineManagerReminderDaysBeforePayday, forKey: .lineManagerReminderDaysBeforePayday)
    }

    func timesheetSubmissionListInput() -> CanonicalBusinessEngine.CanonicalTimesheetSubmissionListInput {
        CanonicalBusinessEngine.CanonicalTimesheetSubmissionListInput(
            paymentRunMode: paymentRunMode.rawValue,
            paymentDates: normalizedPaymentDates.map(String.init),
            recurringPaymentDay: recurringPaymentDay.rawValue,
            timesheetSubmission: timesheetSubmission,
            paymentRunDateRanges: normalizedRanges.map {
                CanonicalBusinessEngine.CanonicalPaymentRunRange(startDay: $0.startDay, endDay: $0.endDay)
            }
        )
    }

    static func timesheetSubmission(from data: [String: Any]) -> [CanonicalBusinessEngine.CanonicalTimesheetSubmissionEntry] {
        guard let raw = data["timesheetSubmission"],
              JSONSerialization.isValidJSONObject(raw),
              let json = try? JSONSerialization.data(withJSONObject: raw),
              let entries = try? JSONDecoder().decode(
                [CanonicalBusinessEngine.CanonicalTimesheetSubmissionEntry].self,
                from: json
              ) else {
            return []
        }
        return entries
    }
}

nonisolated struct OrganizationUILabels: Codable, Hashable, Sendable {
    /// Key/value map shared with web for navigation labels.
    var navigationLabels: [String: String]

    init(navigationLabels: [String: String] = OrganizationUILabels.defaultNavigationLabels) {
        self.navigationLabels = navigationLabels
    }

    func navigationLabel(for key: String, fallback: String) -> String {
        guard let value = navigationLabels[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return fallback
        }
        return value
    }

    static let defaultNavigationLabels: [String: String] = [
        "dashboard_home": "Home",
        "dashboard_projects": "Projects",
        "dashboard_small_works": "Small works",
        "dashboard_operatives": "Operatives",
        "dashboard_managers": "Managers",
        "dashboard_schedule": "My Schedule",
        "dashboard_settings": "Settings",
        "site_audit": "Site audit",
    ]
}

// MARK: - Organisation payroll / working time (hours & OT)

/// Per-weekend-day policy. Sat and Sun are configured independently in org settings.
nonisolated struct OrgWeekendDayPayrollSettings: Codable, Hashable, Sendable {
    /// When `true`, every paid hour that day uses `allHoursMultiplier` (no break deduction).
    var allHoursAtMultiplierMode: Bool
    /// Multiplier for all paid hours when `allHoursAtMultiplierMode` is `true`.
    var allHoursMultiplier: Double
    /// When `allHoursAtMultiplierMode` is `false`, use a custom clock window that counts as `countsAsHours` at standard rate. Hours outside use `outsideStandardWindowMultiplier`.
    var useCustomStandardDayWindow: Bool
    var customStandardStart: String?
    var customStandardEnd: String?
    /// Paid hours credited when the booking covers the defined window (e.g. 8h for 07:30–13:00), as stored. Read only
    /// through `CanonicalBusinessEngine.weekendCountsAsHours(_:policy:)` (RULEBOOK 1.49.0: "Same as Monday–Friday", the
    /// stored number, else 8).
    var countsAsHours: Double?
    /// RULEBOOK 1.49.0 §4.3: "Same as Monday–Friday" — the day's counts-as follows the weekday paid day of the policy in
    /// effect that day. Only a stored `true` turns it on (nil = off, and the key is left out on save).
    var countsAsFollowsWeekday: Bool? = nil
    /// Hours outside the custom standard window (weekend only, when not in all-multiplier mode).
    var outsideStandardWindowMultiplier: Double
    /// RULEBOOK 1.19.0 §4.3: that day's lunch break is paid. `nil` (never saved) and anything but `false` read as paid
    /// (`weekendBreakFor`). Written on every save as `breakPaid != false`, as web's `weekendToFirestore` does.
    var breakPaid: Bool? = nil
    /// RULEBOOK 1.19.0 §4.3: that day's own break length (0–120 minutes). `nil` = the weekday `unpaidBreakMinutes`.
    var breakMinutes: Int? = nil
    /// RULEBOOK 1.19.0 §4.3: that day's own break window. `nil` = the weekday `breakWindowStart` / `breakWindowEnd`.
    var breakWindowStart: String? = nil
    var breakWindowEnd: String? = nil

    /// `breakPaid !== false` (missing = paid).
    var isBreakPaid: Bool { breakPaid != false }

    /// True when two weekend day configs can be batch-booked together (Sat+Sun). Counts-as read through the rulebook
    /// (`weekendCountsAsHours`) with `policy`.
    func equivalentForBatchBooking(_ other: OrgWeekendDayPayrollSettings, policy: OrgPayrollTimePolicy) -> Bool {
        guard allHoursAtMultiplierMode == other.allHoursAtMultiplierMode else { return false }
        if allHoursAtMultiplierMode {
            return abs(allHoursMultiplier - other.allHoursMultiplier) < 0.001
        }
        return useCustomStandardDayWindow == other.useCustomStandardDayWindow
            && customStandardStart == other.customStandardStart
            && customStandardEnd == other.customStandardEnd
            && abs(CanonicalBusinessEngine.weekendCountsAsHours(self, policy: policy)
                - CanonicalBusinessEngine.weekendCountsAsHours(other, policy: policy)) < 0.001
            && abs(outsideStandardWindowMultiplier - other.outsideStandardWindowMultiplier) < 0.001
    }

    static let defaultSaturday: OrgWeekendDayPayrollSettings = .init(
        allHoursAtMultiplierMode: false,
        allHoursMultiplier: 2.0,
        useCustomStandardDayWindow: true,
        customStandardStart: "07:30",
        customStandardEnd: "13:00",
        countsAsHours: 8,
        outsideStandardWindowMultiplier: 2.0
    )

    static let defaultSunday: OrgWeekendDayPayrollSettings = .init(
        allHoursAtMultiplierMode: true,
        allHoursMultiplier: 2.0,
        useCustomStandardDayWindow: false,
        customStandardStart: nil,
        customStandardEnd: nil,
        countsAsHours: nil,
        outsideStandardWindowMultiplier: 2.0
    )
}

nonisolated struct OrgPayrollTimePolicy: Codable, Hashable, Sendable {
    /// Standard day clock start (e.g. 07:30). Mon–Fri reference window for “outside standard” OT.
    var standardDayStart: String
    var standardDayEnd: String
    /// Unpaid break length (minutes) assumed once per continuous work span unless removed on a booking.
    var unpaidBreakMinutes: Int
    /// When `true`, the configured break is paid and not deducted from booked hours.
    var breakPaid: Bool
    /// Paid hours represented by the custom weekend “full day” window (industry default 8). Shown in org UI copy.
    var standardPaidHours: Double
    /// Default placement of unpaid break (org-configurable).
    var breakWindowStart: String
    var breakWindowEnd: String
    /// Mon–Fri: multiplier for time worked outside `standardDayStart`–`standardDayEnd`.
    var weekdayOutsideStandardMultiplier: Double
    var saturday: OrgWeekendDayPayrollSettings
    var sunday: OrgWeekendDayPayrollSettings
    /// When `true`, Sunday uses Saturday’s weekend rules in settings UI and payroll.
    var sundaySameAsSaturday: Bool
    /// RULEBOOK 1.20.0 §4.3: `true` on a policy saved from 1.20.0 — its Monday–Friday paid day is derived from start,
    /// finish and the unpaid break (`weekdayPaidHours`). Nil (missing) on a policy saved earlier, which keeps its stored
    /// `standardPaidHours`. Never set in Swift: a save gets it from `withDerivedWeekdayPaidHours` in the write fields.
    var paidHoursDerived: Bool? = nil

    /// Unpaid break length in hours (from `unpaidBreakMinutes`). Used when deducting break from elapsed clock time.
    var standardUnpaidBreakHours: Double {
        max(0, Double(unpaidBreakMinutes)) / 60.0
    }

    nonisolated static let `default` = OrgPayrollTimePolicy(
        standardDayStart: "07:30",
        standardDayEnd: "16:00",
        unpaidBreakMinutes: 30,
        breakPaid: false,
        standardPaidHours: 8,
        breakWindowStart: "12:00",
        breakWindowEnd: "12:30",
        weekdayOutsideStandardMultiplier: 1.5,
        saturday: .defaultSaturday,
        sunday: .defaultSunday,
        sundaySameAsSaturday: false
    )

    /// Firestore `organizations/{id}.payrollTimePolicy` map.
    nonisolated func asFirestoreDictionary() -> [String: Any] {
        var out: [String: Any] = [
            "standardDayStart": standardDayStart,
            "standardDayEnd": standardDayEnd,
            "unpaidBreakMinutes": unpaidBreakMinutes,
            "breakPaid": breakPaid,
            "standardPaidHours": standardPaidHours,
            "breakWindowStart": breakWindowStart,
            "breakWindowEnd": breakWindowEnd,
            "weekdayOutsideStandardMultiplier": weekdayOutsideStandardMultiplier,
            "saturday": saturday.asFirestoreDictionary(policy: self),
            "sunday": sunday.asFirestoreDictionary(policy: self),
            "sundaySameAsSaturday": sundaySameAsSaturday,
        ]
        // RULEBOOK 1.20.0 (`payrollPolicyToFirestore`): the flag only when set, so a pre-1.20.0 policy reads unchanged.
        if paidHoursDerived == true { out["paidHoursDerived"] = true }
        return out
    }

    /// Merges Firestore map with defaults (partial documents are OK).
    nonisolated static func fromFirestore(_ data: [String: Any]) -> OrgPayrollTimePolicy {
        let start = data["standardDayStart"] as? String ?? OrgPayrollTimePolicy.default.standardDayStart
        let end = data["standardDayEnd"] as? String ?? OrgPayrollTimePolicy.default.standardDayEnd
        let breakMins = (data["unpaidBreakMinutes"] as? NSNumber)?.intValue ?? (data["unpaidBreakMinutes"] as? Int) ?? OrgPayrollTimePolicy.default.unpaidBreakMinutes
        let breakPaid = data["breakPaid"] as? Bool ?? OrgPayrollTimePolicy.default.breakPaid
        let paidHrs = (data["standardPaidHours"] as? NSNumber)?.doubleValue ?? (data["standardPaidHours"] as? Double) ?? OrgPayrollTimePolicy.default.standardPaidHours
        let bws = data["breakWindowStart"] as? String ?? OrgPayrollTimePolicy.default.breakWindowStart
        let bwe = data["breakWindowEnd"] as? String ?? OrgPayrollTimePolicy.default.breakWindowEnd
        let wkMult = (data["weekdayOutsideStandardMultiplier"] as? NSNumber)?.doubleValue ?? (data["weekdayOutsideStandardMultiplier"] as? Double) ?? OrgPayrollTimePolicy.default.weekdayOutsideStandardMultiplier
        let satDict = data["saturday"] as? [String: Any] ?? [:]
        let sunDict = data["sunday"] as? [String: Any] ?? [:]
        let sundaySame = Self.sundayMatchesSaturday(data, sunday: sunDict)
        return OrgPayrollTimePolicy(
            standardDayStart: start,
            standardDayEnd: end,
            unpaidBreakMinutes: breakMins,
            breakPaid: breakPaid,
            standardPaidHours: paidHrs,
            breakWindowStart: bws,
            breakWindowEnd: bwe,
            weekdayOutsideStandardMultiplier: wkMult,
            // A weekend day the company never saved uses the defaults, as `parsePayrollPolicy` does
            // (`DEFAULT_SATURDAY_PAYROLL`, `DEFAULT_SUNDAY_PAYROLL`), not an empty map's 07:30–16:00 at 1.5×.
            saturday: data["saturday"] is [String: Any] ? OrgWeekendDayPayrollSettings.fromFirestore(satDict) : .defaultSaturday,
            sunday: data["sunday"] is [String: Any] ? OrgWeekendDayPayrollSettings.fromFirestore(sunDict) : .defaultSunday,
            sundaySameAsSaturday: sundaySame,
            // RULEBOOK 1.20.0 `parsePayrollPolicy`: only a stored `true` marks a derived policy.
            paidHoursDerived: (data["paidHoursDerived"] as? Bool) == true ? true : nil
        )
    }

    /// `sundaySameAsSaturday` on the policy, or `sunday.sameAsSaturday` when that root key was left out.
    private static func sundayMatchesSaturday(_ data: [String: Any], sunday: [String: Any]) -> Bool {
        let explicit = data["sundaySameAsSaturday"]
        if explicit == nil || explicit is NSNull {
            return Self.flag(sunday["sameAsSaturday"])
        }
        return Self.flag(explicit)
    }

    fileprivate static func flag(_ value: Any?) -> Bool {
        if let flag = value as? Bool { return flag }
        if let number = value as? NSNumber { return number.boolValue }
        return false
    }

    fileprivate static func firstText(_ data: [String: Any], keys: [String]) -> String? {
        for key in keys {
            guard let text = data[key] as? String else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    fileprivate static func firstNumber(_ data: [String: Any], keys: [String]) -> Double? {
        for key in keys {
            if let number = data[key] as? Double { return number }
            if let number = data[key] as? Int { return Double(number) }
            if let number = data[key] as? NSNumber { return number.doubleValue }
        }
        return nil
    }
}

private extension OrgWeekendDayPayrollSettings {
    nonisolated func asFirestoreDictionary(policy: OrgPayrollTimePolicy) -> [String: Any] {
        var out: [String: Any] = [
            "allHoursAtMultiplierMode": allHoursAtMultiplierMode,
            "allHoursMultiplier": allHoursMultiplier,
            "useCustomStandardDayWindow": !allHoursAtMultiplierMode,
            "customStandardStart": customStandardStart ?? "07:30",
            "customStandardEnd": customStandardEnd ?? "16:00",
            // RULEBOOK 1.49.0 (`weekendToFirestore`): the rulebook's counts-as — with "Same as Monday–Friday" the derived
            // value, so older builds read the right number — and the flag only when on.
            "countsAsHours": CanonicalBusinessEngine.weekendCountsAsHours(self, policy: policy),
            "outsideStandardWindowMultiplier": outsideStandardWindowMultiplier,
        ]
        if countsAsFollowsWeekday == true { out["countsAsFollowsWeekday"] = true }
        // RULEBOOK 1.19.0 §4.3 (`weekendToFirestore`): `breakPaid` always (missing reads as paid); the day's own length
        // and window only when set, so a missing field keeps reading as the weekday break.
        out["breakPaid"] = breakPaid != false
        if let breakMinutes { out["breakMinutes"] = breakMinutes }
        if let start = breakWindowStart?.trimmingCharacters(in: .whitespacesAndNewlines), !start.isEmpty {
            out["breakWindowStart"] = start
        }
        if let end = breakWindowEnd?.trimmingCharacters(in: .whitespacesAndNewlines), !end.isEmpty {
            out["breakWindowEnd"] = end
        }
        return out
    }

    nonisolated static func fromFirestore(_ data: [String: Any]) -> OrgWeekendDayPayrollSettings {
        let allMode = OrgPayrollTimePolicy.flag(data["allHoursAtMultiplierMode"])
        let allMult = OrgPayrollTimePolicy.firstNumber(data, keys: ["allHoursMultiplier"]) ?? 2
        let custom = (data["useCustomStandardDayWindow"] as? Bool)
            ?? (data["useCustomStandardDayWindow"] as? NSNumber)?.boolValue
            ?? !allMode
        return OrgWeekendDayPayrollSettings(
            allHoursAtMultiplierMode: allMode,
            allHoursMultiplier: allMult,
            useCustomStandardDayWindow: custom,
            customStandardStart: OrgPayrollTimePolicy.firstText(data, keys: ["customStandardStart", "definedWindowStart"]) ?? "07:30",
            customStandardEnd: OrgPayrollTimePolicy.firstText(data, keys: ["customStandardEnd", "definedWindowEnd"]) ?? "16:00",
            // RULEBOOK 1.49.0: as stored (nil when missing); the one fallback is the rulebook's (`weekendCountsAsHours`).
            countsAsHours: OrgPayrollTimePolicy.firstNumber(data, keys: ["countsAsHours", "countsAsStandardHours"]),
            countsAsFollowsWeekday: Self.storedBreakPaid(data["countsAsFollowsWeekday"]) == true ? true : nil,
            outsideStandardWindowMultiplier: OrgPayrollTimePolicy.firstNumber(
                data,
                keys: ["outsideStandardWindowMultiplier", "outsideWindowMultiplier"]
            ) ?? 1.5,
            breakPaid: Self.storedBreakPaid(data["breakPaid"]),
            breakMinutes: OrgPayrollTimePolicy.firstNumber(data, keys: ["breakMinutes"])
                .flatMap { $0.isFinite ? Int(Swift.min(120, Swift.max(0, $0)).rounded()) : nil },
            breakWindowStart: OrgPayrollTimePolicy.firstText(data, keys: ["breakWindowStart"]),
            breakWindowEnd: OrgPayrollTimePolicy.firstText(data, keys: ["breakWindowEnd"])
        )
    }

    /// RULEBOOK 1.19.0 `parsePayrollPolicy`: only a stored `false` is unpaid; a stored `true` stays `true`; anything
    /// else (missing) stays nil and reads as paid.
    nonisolated static func storedBreakPaid(_ value: Any?) -> Bool? {
        // Only a real boolean counts (the script tests `breakPaid !== false`); a stored 0 or "false" text is not `false`.
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }
}

nonisolated struct WorkingHours: Codable, Hashable, Sendable {
    var startTime: String // "08:00"
    var endTime: String   // "17:00"
    var lunchBreak: Int   // minutes
    var workingDays: Set<Weekday>
    
    nonisolated init(
        startTime: String = "07:30",
        endTime: String = "16:00",
        lunchBreak: Int = 30,
        workingDays: Set<Weekday> = [.monday, .tuesday, .wednesday, .thursday, .friday]
    ) {
        self.startTime = startTime
        self.endTime = endTime
        self.lunchBreak = lunchBreak
        self.workingDays = workingDays
    }
}

nonisolated enum Weekday: String, CaseIterable, Codable, Hashable, Sendable {
    case monday = "Monday"
    case tuesday = "Tuesday"
    case wednesday = "Wednesday"
    case thursday = "Thursday"
    case friday = "Friday"
    case saturday = "Saturday"
    case sunday = "Sunday"
    
    var shortName: String {
        switch self {
        case .monday: return "Mon"
        case .tuesday: return "Tue"
        case .wednesday: return "Wed"
        case .thursday: return "Thu"
        case .friday: return "Fri"
        case .saturday: return "Sat"
        case .sunday: return "Sun"
        }
    }
}

nonisolated struct HolidayCalendar: Codable, Hashable, Sendable {
    var holidays: [Holiday]
    var bankHolidays: Set<Date>
    
    init(holidays: [Holiday] = [], bankHolidays: Set<Date> = []) {
        self.holidays = holidays
        self.bankHolidays = bankHolidays
    }
}

nonisolated struct Holiday: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var name: String
    var date: Date
    var isRecurring: Bool
    
    init(id: UUID = UUID(), name: String, date: Date, isRecurring: Bool = false) {
        self.id = id
        self.name = name
        self.date = date
        self.isRecurring = isRecurring
    }
}

// MARK: - Verification Models

struct VerificationCode: Identifiable, Codable, Hashable {
    let id: UUID
    var code: String
    var email: String
    var expiresAt: Date
    var isUsed: Bool
    var createdAt: Date
    var remainingAttempts: Int
    
    init(
        id: UUID = UUID(),
        code: String,
        email: String,
        expiresAt: Date,
        isUsed: Bool = false,
        createdAt: Date = Date(),
        remainingAttempts: Int = 3
    ) {
        self.id = id
        self.code = code
        self.email = email
        self.expiresAt = expiresAt
        self.isUsed = isUsed
        self.createdAt = createdAt
        self.remainingAttempts = remainingAttempts
    }
    
    var isExpired: Bool {
        return Date() > expiresAt
    }
    
    var isValid: Bool {
        return !isExpired && !isUsed && remainingAttempts > 0
    }
}

// MARK: - App State Models

nonisolated struct AppSettings: Codable, Sendable {
    var theme: ThemePreference
    var colorScheme: AppColorScheme
    var organizationId: UUID?
    var lastSyncDate: Date?
    var autoSync: Bool
    var notifications: NotificationSettings
    var myScheduleOptions: MyScheduleOptions
    
    nonisolated init(
        theme: ThemePreference = .light, // Default to light mode always
        colorScheme: AppColorScheme = .blue, // Default to blue
        organizationId: UUID? = nil,
        lastSyncDate: Date? = nil,
        autoSync: Bool = true,
        notifications: NotificationSettings = NotificationSettings(),
        myScheduleOptions: MyScheduleOptions = MyScheduleOptions()
    ) {
        self.theme = theme
        self.colorScheme = colorScheme
        self.organizationId = organizationId
        self.lastSyncDate = lastSyncDate
        self.autoSync = autoSync
        self.notifications = notifications
        self.myScheduleOptions = myScheduleOptions
    }
    
    nonisolated enum CodingKeys: String, CodingKey {
        case theme, colorScheme, organizationId, lastSyncDate, autoSync, notifications, myScheduleOptions
    }
    
    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        theme = try container.decodeIfPresent(ThemePreference.self, forKey: .theme) ?? .light
        // Default to blue if colorScheme is missing (for backward compatibility)
        colorScheme = try container.decodeIfPresent(AppColorScheme.self, forKey: .colorScheme) ?? .blue
        organizationId = try container.decodeIfPresent(UUID.self, forKey: .organizationId)
        lastSyncDate = try container.decodeIfPresent(Date.self, forKey: .lastSyncDate)
        autoSync = try container.decode(Bool.self, forKey: .autoSync)
        notifications = try container.decode(NotificationSettings.self, forKey: .notifications)
        myScheduleOptions = try container.decodeIfPresent(MyScheduleOptions.self, forKey: .myScheduleOptions) ?? MyScheduleOptions()
    }
    
    nonisolated func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(theme, forKey: .theme)
        try container.encode(colorScheme, forKey: .colorScheme)
        try container.encodeIfPresent(organizationId, forKey: .organizationId)
        try container.encodeIfPresent(lastSyncDate, forKey: .lastSyncDate)
        try container.encode(autoSync, forKey: .autoSync)
        try container.encode(notifications, forKey: .notifications)
        try container.encode(myScheduleOptions, forKey: .myScheduleOptions)
    }
}

nonisolated struct MyScheduleOptions: Codable, Sendable, Hashable {
    var showOffice: Bool
    var showWorkingFromHome: Bool
    var showSiteSurvey: Bool
    var customItems: [String]
    var customItemEnabled: [String: Bool]
    
    nonisolated init(
        showOffice: Bool = true,
        showWorkingFromHome: Bool = true,
        showSiteSurvey: Bool = true,
        customItems: [String] = [],
        customItemEnabled: [String: Bool] = [:]
    ) {
        self.showOffice = showOffice
        self.showWorkingFromHome = showWorkingFromHome
        self.showSiteSurvey = showSiteSurvey
        self.customItems = customItems
        if customItemEnabled.isEmpty {
            self.customItemEnabled = Dictionary(customItems.map { ($0, true) }, uniquingKeysWith: { first, _ in first })
        } else {
            self.customItemEnabled = customItemEnabled
        }
    }

    nonisolated enum CodingKeys: String, CodingKey {
        case showOffice, showWorkingFromHome, showSiteSurvey, customItems, customItemEnabled
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        showOffice = try container.decodeIfPresent(Bool.self, forKey: .showOffice) ?? true
        showWorkingFromHome = try container.decodeIfPresent(Bool.self, forKey: .showWorkingFromHome) ?? true
        showSiteSurvey = try container.decodeIfPresent(Bool.self, forKey: .showSiteSurvey) ?? true
        customItems = try container.decodeIfPresent([String].self, forKey: .customItems) ?? []
        let rawMap = try container.decodeIfPresent([String: Bool].self, forKey: .customItemEnabled) ?? [:]
        if rawMap.isEmpty {
            customItemEnabled = Dictionary(customItems.map { ($0, true) }, uniquingKeysWith: { first, _ in first })
        } else {
            // Keep only known custom items and default missing values to true.
            customItemEnabled = Dictionary(customItems.map { ($0, rawMap[$0] ?? true) }, uniquingKeysWith: { first, _ in first })
        }
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(showOffice, forKey: .showOffice)
        try container.encode(showWorkingFromHome, forKey: .showWorkingFromHome)
        try container.encode(showSiteSurvey, forKey: .showSiteSurvey)
        try container.encode(customItems, forKey: .customItems)
        let normalized = Dictionary(customItems.map { ($0, customItemEnabled[$0] ?? true) }, uniquingKeysWith: { first, _ in first })
        try container.encode(normalized, forKey: .customItemEnabled)
    }
}

nonisolated struct NotificationSettings: Codable, Equatable, Sendable {
    var bookingConflicts: Bool
    var projectDeadlines: Bool
    var operativeAvailability: Bool
    var dailyReports: Bool
    var materialOrderCutOff: Bool
    var materialCutOffHour: Int
    var materialCutOffMinute: Int
    var materialCutOffOnSaturday: Bool
    var materialCutOffOnSunday: Bool
    var annualLeaveRequests: Bool
    var annualLeaveDecisions: Bool
    var projectCreated: Bool
    var smallWorksCreated: Bool
    var materialAdded: Bool
    var bookingCreated: Bool
    var operativeCreated: Bool
    var managerCreated: Bool
    var clientCreated: Bool
    var warningRemoved: Bool
    var taskAssigned: Bool
    var toolboxTalkIssued: Bool
    var timesheetSignoff: Bool
    var qualificationExpiry: Bool
    var lineManagerPeerUpdate: Bool
    /// Canonical toggle values from `parseUserNotificationPreferences`. Nil until that call answers.
    var preferenceValues: [String: Bool]?

    nonisolated init(
        bookingConflicts: Bool = true,
        projectDeadlines: Bool = true,
        operativeAvailability: Bool = false,
        dailyReports: Bool = false,
        materialOrderCutOff: Bool = true,
        materialCutOffHour: Int = 16,
        materialCutOffMinute: Int = 0,
        materialCutOffOnSaturday: Bool = false,
        materialCutOffOnSunday: Bool = false,
        annualLeaveRequests: Bool = true,
        annualLeaveDecisions: Bool = true,
        projectCreated: Bool = true,
        smallWorksCreated: Bool = true,
        materialAdded: Bool = true,
        bookingCreated: Bool = true,
        operativeCreated: Bool = true,
        managerCreated: Bool = true,
        clientCreated: Bool = true,
        warningRemoved: Bool = true,
        taskAssigned: Bool = true,
        toolboxTalkIssued: Bool = true,
        timesheetSignoff: Bool = true,
        qualificationExpiry: Bool = true,
        lineManagerPeerUpdate: Bool = true,
        preferenceValues: [String: Bool]? = nil
    ) {
        self.bookingConflicts = bookingConflicts
        self.projectDeadlines = projectDeadlines
        self.operativeAvailability = operativeAvailability
        self.dailyReports = dailyReports
        self.materialOrderCutOff = materialOrderCutOff
        self.materialCutOffHour = materialCutOffHour
        self.materialCutOffMinute = materialCutOffMinute
        self.materialCutOffOnSaturday = materialCutOffOnSaturday
        self.materialCutOffOnSunday = materialCutOffOnSunday
        self.annualLeaveRequests = annualLeaveRequests
        self.annualLeaveDecisions = annualLeaveDecisions
        self.projectCreated = projectCreated
        self.smallWorksCreated = smallWorksCreated
        self.materialAdded = materialAdded
        self.bookingCreated = bookingCreated
        self.operativeCreated = operativeCreated
        self.managerCreated = managerCreated
        self.clientCreated = clientCreated
        self.warningRemoved = warningRemoved
        self.taskAssigned = taskAssigned
        self.toolboxTalkIssued = toolboxTalkIssued
        self.timesheetSignoff = timesheetSignoff
        self.qualificationExpiry = qualificationExpiry
        self.lineManagerPeerUpdate = lineManagerPeerUpdate
        self.preferenceValues = preferenceValues
    }

    nonisolated enum CodingKeys: String, CodingKey {
        case bookingConflicts, projectDeadlines, operativeAvailability, dailyReports, materialOrderCutOff
        case materialCutOffHour, materialCutOffMinute, materialCutOffOnSaturday, materialCutOffOnSunday
        case annualLeaveRequests, annualLeaveDecisions, projectCreated, smallWorksCreated, materialAdded
        case bookingCreated, operativeCreated, managerCreated, clientCreated, warningRemoved
        case taskAssigned, toolboxTalkIssued, timesheetSignoff, qualificationExpiry, lineManagerPeerUpdate
        case preferenceValues
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        bookingConflicts = try container.decodeIfPresent(Bool.self, forKey: .bookingConflicts) ?? true
        projectDeadlines = try container.decodeIfPresent(Bool.self, forKey: .projectDeadlines) ?? true
        operativeAvailability = try container.decodeIfPresent(Bool.self, forKey: .operativeAvailability) ?? false
        dailyReports = try container.decodeIfPresent(Bool.self, forKey: .dailyReports) ?? false
        materialOrderCutOff = try container.decodeIfPresent(Bool.self, forKey: .materialOrderCutOff) ?? true
        materialCutOffHour = try container.decodeIfPresent(Int.self, forKey: .materialCutOffHour) ?? 16
        materialCutOffMinute = try container.decodeIfPresent(Int.self, forKey: .materialCutOffMinute) ?? 0
        materialCutOffOnSaturday = try container.decodeIfPresent(Bool.self, forKey: .materialCutOffOnSaturday) ?? false
        materialCutOffOnSunday = try container.decodeIfPresent(Bool.self, forKey: .materialCutOffOnSunday) ?? false
        annualLeaveRequests = try container.decodeIfPresent(Bool.self, forKey: .annualLeaveRequests) ?? true
        annualLeaveDecisions = try container.decodeIfPresent(Bool.self, forKey: .annualLeaveDecisions) ?? true
        projectCreated = try container.decodeIfPresent(Bool.self, forKey: .projectCreated) ?? true
        smallWorksCreated = try container.decodeIfPresent(Bool.self, forKey: .smallWorksCreated) ?? true
        materialAdded = try container.decodeIfPresent(Bool.self, forKey: .materialAdded) ?? true
        bookingCreated = try container.decodeIfPresent(Bool.self, forKey: .bookingCreated) ?? true
        operativeCreated = try container.decodeIfPresent(Bool.self, forKey: .operativeCreated) ?? true
        managerCreated = try container.decodeIfPresent(Bool.self, forKey: .managerCreated) ?? true
        clientCreated = try container.decodeIfPresent(Bool.self, forKey: .clientCreated) ?? true
        warningRemoved = try container.decodeIfPresent(Bool.self, forKey: .warningRemoved) ?? true
        taskAssigned = try container.decodeIfPresent(Bool.self, forKey: .taskAssigned) ?? true
        toolboxTalkIssued = try container.decodeIfPresent(Bool.self, forKey: .toolboxTalkIssued) ?? true
        timesheetSignoff = try container.decodeIfPresent(Bool.self, forKey: .timesheetSignoff) ?? true
        qualificationExpiry = try container.decodeIfPresent(Bool.self, forKey: .qualificationExpiry) ?? true
        lineManagerPeerUpdate = try container.decodeIfPresent(Bool.self, forKey: .lineManagerPeerUpdate) ?? true
        preferenceValues = try container.decodeIfPresent([String: Bool].self, forKey: .preferenceValues)
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(bookingConflicts, forKey: .bookingConflicts)
        try container.encode(projectDeadlines, forKey: .projectDeadlines)
        try container.encode(operativeAvailability, forKey: .operativeAvailability)
        try container.encode(dailyReports, forKey: .dailyReports)
        try container.encode(materialOrderCutOff, forKey: .materialOrderCutOff)
        try container.encode(materialCutOffHour, forKey: .materialCutOffHour)
        try container.encode(materialCutOffMinute, forKey: .materialCutOffMinute)
        try container.encode(materialCutOffOnSaturday, forKey: .materialCutOffOnSaturday)
        try container.encode(materialCutOffOnSunday, forKey: .materialCutOffOnSunday)
        try container.encode(annualLeaveRequests, forKey: .annualLeaveRequests)
        try container.encode(annualLeaveDecisions, forKey: .annualLeaveDecisions)
        try container.encode(projectCreated, forKey: .projectCreated)
        try container.encode(smallWorksCreated, forKey: .smallWorksCreated)
        try container.encode(materialAdded, forKey: .materialAdded)
        try container.encode(bookingCreated, forKey: .bookingCreated)
        try container.encode(operativeCreated, forKey: .operativeCreated)
        try container.encode(managerCreated, forKey: .managerCreated)
        try container.encode(clientCreated, forKey: .clientCreated)
        try container.encode(warningRemoved, forKey: .warningRemoved)
        try container.encode(taskAssigned, forKey: .taskAssigned)
        try container.encode(toolboxTalkIssued, forKey: .toolboxTalkIssued)
        try container.encode(timesheetSignoff, forKey: .timesheetSignoff)
        try container.encode(qualificationExpiry, forKey: .qualificationExpiry)
        try container.encode(lineManagerPeerUpdate, forKey: .lineManagerPeerUpdate)
        try container.encodeIfPresent(preferenceValues, forKey: .preferenceValues)
    }

    /// The script's value for a toggle key. A missing key is on. A nil map has not been parsed yet.
    func canonicalPreferenceIsOn(_ key: String) -> Bool {
        guard let preferenceValues, preferenceValues.keys.contains(key) else { return true }
        return preferenceValues[key] != false
    }

    mutating func setCanonicalPreference(_ key: String, enabled: Bool) {
        var values = preferenceValues ?? [:]
        values[key] = enabled
        preferenceValues = values
        if key == "materialOrderCutOff" { materialOrderCutOff = enabled }
        if key == "qualificationExpiry" { qualificationExpiry = enabled }
    }

    /// Replaces the toggle map with the script's parse. Does not touch legacy keys or the cut-off clock.
    mutating func applyCanonicalPreferences(_ parsed: [String: Bool]) {
        preferenceValues = parsed
        if let value = parsed["materialOrderCutOff"] { materialOrderCutOff = value }
        if let value = parsed["qualificationExpiry"] { qualificationExpiry = value }
    }

    func isEnabled(_ key: UserNotificationToggle) -> Bool {
        switch key {
        case .materialOrderCutOff: return materialOrderCutOff
        case .annualLeaveRequests: return annualLeaveRequests
        case .annualLeaveDecisions: return annualLeaveDecisions
        case .projectCreated: return projectCreated
        case .smallWorksCreated: return smallWorksCreated
        case .bookingConflicts: return bookingConflicts
        case .materialAdded: return materialAdded
        case .bookingCreated: return bookingCreated
        case .operativeCreated: return operativeCreated
        case .managerCreated: return managerCreated
        case .clientCreated: return clientCreated
        case .warningRemoved: return warningRemoved
        case .taskAssigned: return taskAssigned
        case .toolboxTalkIssued: return toolboxTalkIssued
        case .timesheetSignoff: return timesheetSignoff
        case .qualificationExpiry: return qualificationExpiry
        case .lineManagerPeerUpdate: return lineManagerPeerUpdate
        }
    }

    mutating func set(_ key: UserNotificationToggle, enabled: Bool) {
        switch key {
        case .materialOrderCutOff: materialOrderCutOff = enabled
        case .annualLeaveRequests: annualLeaveRequests = enabled
        case .annualLeaveDecisions: annualLeaveDecisions = enabled
        case .projectCreated: projectCreated = enabled
        case .smallWorksCreated: smallWorksCreated = enabled
        case .bookingConflicts: bookingConflicts = enabled
        case .materialAdded: materialAdded = enabled
        case .bookingCreated: bookingCreated = enabled
        case .operativeCreated: operativeCreated = enabled
        case .managerCreated: managerCreated = enabled
        case .clientCreated: clientCreated = enabled
        case .warningRemoved: warningRemoved = enabled
        case .taskAssigned: taskAssigned = enabled
        case .toolboxTalkIssued: toolboxTalkIssued = enabled
        case .timesheetSignoff: timesheetSignoff = enabled
        case .qualificationExpiry: qualificationExpiry = enabled
        case .lineManagerPeerUpdate: lineManagerPeerUpdate = enabled
        }
    }
}

nonisolated enum UserNotificationToggle: String, CaseIterable, Identifiable, Sendable {
    case materialOrderCutOff
    case annualLeaveRequests
    case annualLeaveDecisions
    case projectCreated
    case smallWorksCreated
    case bookingConflicts
    case materialAdded
    case bookingCreated
    case operativeCreated
    case managerCreated
    case clientCreated
    case warningRemoved
    case taskAssigned
    case toolboxTalkIssued
    case timesheetSignoff
    case qualificationExpiry
    case lineManagerPeerUpdate

    var id: String { rawValue }

    var title: String {
        switch self {
        case .materialOrderCutOff: return "Material order cut-off"
        case .annualLeaveRequests: return "Annual leave requests"
        case .annualLeaveDecisions: return "Annual leave approved or declined"
        case .projectCreated: return "New project created"
        case .smallWorksCreated: return "New small works"
        case .bookingConflicts: return "Booking clashes"
        case .materialAdded: return "New material order"
        case .bookingCreated: return "You've been booked"
        case .operativeCreated: return "New operative created"
        case .managerCreated: return "New manager created"
        case .clientCreated: return "New client created"
        case .warningRemoved: return "Warning dismissed"
        case .taskAssigned: return "Tasks assigned or completed"
        case .toolboxTalkIssued: return "Toolbox talk issued"
        case .timesheetSignoff: return "Timesheet sign-off"
        case .qualificationExpiry: return "Qualification expiry"
        case .lineManagerPeerUpdate: return "Line manager peer updates"
        }
    }

    var subtitle: String {
        switch self {
        case .materialOrderCutOff:
            return "Daily reminder at the time set in organisation settings."
        case .annualLeaveRequests:
            return "When someone you manage requests annual leave."
        case .annualLeaveDecisions:
            return "When your annual leave is approved or declined."
        case .projectCreated:
            return "When a new project is added."
        case .smallWorksCreated:
            return "When new small works are added."
        case .bookingConflicts:
            return "When two bookings overlap."
        case .materialAdded:
            return "When a material order is placed."
        case .bookingCreated:
            return "When you are booked onto a job."
        case .operativeCreated:
            return "When a new operative is added."
        case .managerCreated:
            return "When a new manager is added."
        case .clientCreated:
            return "When a new client is added."
        case .warningRemoved:
            return "When someone dismisses a warning."
        case .taskAssigned:
            return "When a task is assigned to you or marked complete."
        case .toolboxTalkIssued:
            return "When a toolbox talk is issued to you."
        case .timesheetSignoff:
            return "When a timesheet needs your sign-off or has been signed."
        case .qualificationExpiry:
            return "Reminders before qualifications expire."
        case .lineManagerPeerUpdate:
            return "When another line manager actions a shared request."
        }
    }

    static func preference(for type: AppNotification.NotificationType) -> UserNotificationToggle? {
        switch type {
        case .bookingCreated: return .bookingCreated
        // RULEBOOK 1.138.1: the `bookingCancelled` toggle (CanonicalBusinessEngine.notificationPreferenceAllowsDelivery), not a legacy toggle.
        case .bookingCancelled: return nil
        case .operativeCreated: return .operativeCreated
        // RULEBOOK 1.31.0: company activity (`companyActivity` toggle, read by the script).
        case .operativeDeleted, .jobManagerRemoved, .annualLeaveAdjusted: return nil
        case .managerCreated: return .managerCreated
        case .clientCreated: return .clientCreated
        case .projectCreated: return .projectCreated
        case .smallWorksCreated: return .smallWorksCreated
        case .bookingClash: return .bookingConflicts
        case .warningRemoved: return .warningRemoved
        case .taskCompleted, .taskCreated: return .taskAssigned
        case .holidayRequestSubmitted: return .annualLeaveRequests
        case .holidayRequestApproved, .holidayRequestDeclined, .holidayCancelledByManager, .holidayBookedForYou: return .annualLeaveDecisions
        case .timesheetPendingManagerSignoff, .timesheetSignedByManager, .timesheetBookingsChanged, .timesheetRevisionToSign, .timesheetSignOffReminder: return .timesheetSignoff
        case .lineManagerPeerUpdate: return .lineManagerPeerUpdate
        case .materialAdded, .materialOrderPlaced: return .materialAdded
        // `notificationPreferenceKeyForType` maps hs_toolbox_reminder to the toolbox talk toggle.
        case .toolboxTalkIssued, .hsToolboxReminder: return .toolboxTalkIssued
        case .qualificationExpiry: return .qualificationExpiry
        case .materialOrderCutOff: return .materialOrderCutOff
        case .deadlineAssigned, .deadlineReminder, .deadlineDue: return nil
        case .variationAdded, .variationFromTracker, .variationNumbersUpdated, .variation, .variationRenumbered: return nil
        case .timesheetSubmissionReminder: return nil
        case .ideaStatus, .ideaShipped, .ideaComment, .ideaMerged: return nil
        case .pushTest: return nil
        case .bookedOntoJob: return .bookingCreated
        case .materialOrderCreated: return .materialAdded
        // RULEBOOK 1.29.0: the `overtime` toggle (CanonicalBusinessEngine.notificationPreferenceAllowsDelivery), not a legacy toggle.
        case .overtimeRequestSubmitted, .overtimeRequestReviewed, .bookingHoursChangedByOwner: return nil
        case .unknown: return nil
        }
    }
}


