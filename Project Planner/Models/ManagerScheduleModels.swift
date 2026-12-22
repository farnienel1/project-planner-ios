//
//  ManagerScheduleModels.swift
//  Project Planner
//
//  Where admins/managers book themselves (site or office) by day – AM, PM, Full Day.
//

import Foundation

/// One booking of an admin/manager to a site (project/small work) or office for a given day and slot.
struct ManagerSiteBooking: Identifiable, Codable, Hashable {
    let id: UUID
    /// Firebase Auth UID of the admin/manager
    var userId: String
    var date: Date
    var timeSlot: ManagerTimeSlot
    var locationType: ManagerLocationType
    /// Project or small work ID when locationType is .project or .smallWork; nil for .office
    var locationId: UUID?
    /// Optional display name when `locationType == .custom`
    var customLocationName: String?
    /// Clock times for hour-based bookings (`timeSlot == .customHours`), `"HH:mm"` (e.g. `07:30`). Legacy AM/PM/full day omit these.
    var workStartTime: String?
    var workEndTime: String?
    /// When true, payroll can treat the org unpaid break as not applying to this booking (policy-dependent).
    var isBreakRemoved: Bool
    /// Optional stable id when several docs were created as one group action (dissolve-on-diverge is future UI).
    var bookingGroupId: String?
    /// RULEBOOK 1.29.0 §25: the booking's own overtime rate (`otMultiplierOverride`, 1–3; nil = the organisation's),
    /// as `parseManagerSiteBookingDocument` reads it (CanonicalBusinessEngine, `OvertimeBookingInputs.managerSiteRates`).
    var otMultiplierOverride: Double? = nil
    var createdAt: Date
    var updatedAt: Date
    /// The Firestore document id when `id.uuidString` would not spell it the same way (RULEBOOK 1.7.0 §1:
    /// stored case, a non-UUID id is kept).
    var documentId: String? = nil
    /// `locationId` exactly as stored (a lower-case or non-UUID job id), nil when made in this app.
    var locationKey: String? = nil
    /// RULEBOOK 1.98.0 §8 `BOOKING_RESTORED_FROM_FIELD`: the booking a reviewer's Cancel changes re-created this one
    /// from (`restoredFrom`, as `parseBookingDocument` reads it); nil on every other booking. Read only.
    var restoredFrom: String? = nil
    /// RULEBOOK 1.138.0 §1, §13: the signed-in account that made the booking (`bookedBy` is a name). Set once when it is
    /// created, never on an edit; nil on a booking stored before it. `bookingCancelledNotices` finds the booker by it.
    var bookedByUserId: String? = nil

    /// The document id under `organizations/{orgId}/managerSiteBookings`.
    var documentKey: String { documentId ?? id.uuidString }

    /// The `locationId` written to Firestore: the stored id while the booking is still on that job.
    var storedLocationId: String? {
        locationId.map { WorkDocumentKeys.storedId(for: $0, key: locationKey) }
    }

    init(
        id: UUID = UUID(),
        userId: String,
        date: Date,
        timeSlot: ManagerTimeSlot,
        locationType: ManagerLocationType,
        locationId: UUID? = nil,
        customLocationName: String? = nil,
        workStartTime: String? = nil,
        workEndTime: String? = nil,
        isBreakRemoved: Bool = false,
        bookingGroupId: String? = nil,
        otMultiplierOverride: Double? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.userId = userId
        self.date = date
        self.timeSlot = timeSlot
        self.locationType = locationType
        self.locationId = locationId
        self.customLocationName = customLocationName
        self.workStartTime = workStartTime
        self.workEndTime = workEndTime
        self.isBreakRemoved = isBreakRemoved
        self.bookingGroupId = bookingGroupId
        self.otMultiplierOverride = otMultiplierOverride
        self.createdAt = createdAt ?? Date()
        self.updatedAt = updatedAt ?? Date()
    }
}

enum ManagerTimeSlot: String, CaseIterable, Identifiable, Codable {
    case morning = "AM"
    case afternoon = "PM"
    case fullDay = "FULL_DAY"
    /// Clock-window booking; use `workStartTime` / `workEndTime` when persisting hours.
    case customHours = "CUSTOM_HOURS"

    var id: String { rawValue }

    /// A manager day saved as `FULL DAY` is the same slot as `FULL_DAY`.
    static func fromStored(_ raw: String) -> ManagerTimeSlot? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = ManagerTimeSlot(rawValue: trimmed) { return direct }
        switch CanonicalBusinessEngine.namedSlotKind(trimmed) {
        case "FULL_DAY": return .fullDay
        case "AM": return .morning
        case "PM": return .afternoon
        case "CUSTOM": return .customHours
        default: return nil
        }
    }

    var displayName: String {
        switch self {
        case .morning: return "AM"
        case .afternoon: return "PM"
        case .fullDay: return "FULL DAY"
        case .customHours: return "Custom"
        }
    }
}

enum ManagerLocationType: String, CaseIterable, Identifiable, Codable {
    case project = "project"
    case smallWork = "small_work"
    case office = "office"
    case workingFromHome = "working_from_home"
    case siteSurvey = "site_survey"
    case custom = "custom"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .project: return "Project"
        case .smallWork: return "Small Work"
        case .office: return "Office"
        case .workingFromHome: return "Working From Home"
        case .siteSurvey: return "Site Survey"
        case .custom: return "Custom"
        }
    }
}

extension ManagerSiteBooking {
    /// Maps a persisted manager booking into the hours editor (always opens as a clock window).
    func hoursEditChoice(policy: OrgPayrollTimePolicy) -> OperativeDayBookingChoice {
        if timeSlot == .customHours,
           let s = workStartTime, let e = workEndTime,
           !s.isEmpty, !e.isEmpty {
            return OperativeDayBookingChoice(
                timeSlot: .customHours,
                workStartTime: s,
                workEndTime: e,
                isBreakRemoved: isBreakRemoved,
                otMultiplierOverride: otMultiplierOverride
            )
        }
        return OperativeDayBookingChoice(
            timeSlot: .customHours,
            workStartTime: policy.standardDayStart,
            workEndTime: policy.standardDayEnd,
            isBreakRemoved: isBreakRemoved,
            otMultiplierOverride: otMultiplierOverride
        )
    }
}
