//
//  CanonicalBusinessEngine.swift
//  Project Planner
//
//  Evaluates lib/canonical from the web app. The JavaScript file is generated;
//  do not edit canonical-business.js by hand.
//

import CryptoKit
import Foundation
import JavaScriptCore

struct CanonicalDayWindow: Equatable {
    let startDayKey: String
    let endDayKey: String
}

/// Half-open `[start, end)` in minutes since midnight, the script's `MinuteInterval`.
nonisolated struct CanonicalMinuteInterval: Codable, Hashable, Sendable {
    let start: Int
    let end: Int

    init(start: Int, end: Int) {
        self.start = start
        self.end = end
    }

    init(_ tuple: (Int, Int)) {
        self.init(start: tuple.0, end: tuple.1)
    }

    var tuple: (Int, Int) { (start, end) }
    var minutes: Int { max(0, end - start) }
}

/// The script's `StandardDayInput`. Fields go through unchanged; the script applies the
/// 07:30–16:00 day and 12:00–12:30 break fallbacks.
nonisolated struct CanonicalStandardDayInput: Codable, Hashable, Sendable {
    var standardDayStart: String?
    var standardDayEnd: String?
    var breakWindowStart: String?
    var breakWindowEnd: String?

    init(
        standardDayStart: String? = nil,
        standardDayEnd: String? = nil,
        breakWindowStart: String? = nil,
        breakWindowEnd: String? = nil
    ) {
        self.standardDayStart = standardDayStart
        self.standardDayEnd = standardDayEnd
        self.breakWindowStart = breakWindowStart
        self.breakWindowEnd = breakWindowEnd
    }

    /// The organisation policy as stored. Weekday callers pass this.
    init(policy: OrgPayrollTimePolicy) {
        self.init(
            standardDayStart: policy.standardDayStart,
            standardDayEnd: policy.standardDayEnd,
            breakWindowStart: policy.breakWindowStart,
            breakWindowEnd: policy.breakWindowEnd
        )
    }
}

/// The script's `HalfDayWindows`: the standard day and its AM and PM halves.
nonisolated struct CanonicalHalfDayWindows: Codable, Hashable, Sendable {
    let day: CanonicalMinuteInterval
    let am: CanonicalMinuteInterval
    let pm: CanonicalMinuteInterval
    /// `break` when the unpaid break separates the halves, `midpoint` otherwise.
    let pivot: String
    let breakWindow: CanonicalMinuteInterval?
}

/// One person the leave-coverage scan knows about (`LeavePerson` in the script).
nonisolated struct CanonicalLeavePerson: Codable, Hashable, Sendable {
    var personKey: String
    var name: String
    var userId: String?
    var operativeIds: [String]?
}

/// One annual-leave record (`LeaveRecord` in the script).
nonisolated struct CanonicalLeaveRecord: Codable, Hashable, Sendable {
    var id: String
    var userId: String?
    var operativeId: String?
    var startDayKey: String
    var endDayKey: String
    var timeSlot: String?
    var approved: Bool
}

/// One booking the leave-coverage scan compares against leave (`LeaveBooking` in the script).
nonisolated struct CanonicalLeaveBooking: Codable, Hashable, Sendable {
    var id: String
    /// Operative id for operative bookings, user id for manager bookings.
    var personId: String
    /// `operative` or `manager`.
    var kind: String
    var dayKey: String
    var timeSlot: String?
    var workStartTime: String?
    var workEndTime: String?
    var label: String?
}

/// Payload for `leaveCoverageRows` (`LeaveCoverageInput` in the script).
nonisolated struct CanonicalLeaveCoverageInput: Codable, Hashable, Sendable {
    var timeZone: String? = OrganizationRulebookContext.timeZoneIdentifier
    var startDayKey: String
    var endDayKey: String
    var day: CanonicalStandardDayInput?
    var includeWeekends: Bool
    var excludedUserIds: [String]?
    var people: [CanonicalLeavePerson]
    var leave: [CanonicalLeaveRecord]
    var bookings: [CanonicalLeaveBooking]
    /// RULEBOOK 1.120.0 §5: the region's bank holidays (`OrganizationBankHolidays.dayKeys`). A half day on one gives no
    /// `leave_cover` row. Nil is none.
    var bankHolidayDayKeys: [String]? = nil
}

/// One booking that overlaps a leave window (`LeaveClashEntry` in the script).
nonisolated struct CanonicalLeaveClashEntry: Codable, Hashable, Sendable {
    let bookingId: String
    let kind: String
    let label: String
    let start: Int
    let end: Int
    let overlapStart: Int
    let overlapEnd: Int
}

/// One leave warning (`LeaveCoverageRow` in the script). `kind` is `leave_clash` or `leave_cover`.
nonisolated struct CanonicalLeaveCoverageRow: Codable, Hashable, Sendable {
    let id: String
    let kind: String
    let personKey: String
    let personName: String
    let userId: String?
    let operativeId: String?
    let dayKey: String
    let leaveId: String
    let leaveSlot: String
    let leaveLabel: String
    let leaveWindow: CanonicalMinuteInterval
    let clashes: [CanonicalLeaveClashEntry]
    let workingWindow: CanonicalMinuteInterval?
    let missing: [CanonicalMinuteInterval]
    let missingHours: Double
    let bookedHours: Double
    let severity: String
    let title: String
    let message: String
}

/// One account `unbookedLabourRows` considers (`LabourPerson` in the script).
nonisolated struct CanonicalUnbookedLabourPerson: Codable, Equatable, Sendable {
    var id: String
    var email: String
    var name: String
    var isActive: Bool
    var passwordSet: Bool
    var isOperativeMode: Bool
    var isManager: Bool
    var isAdmin: Bool
    var isSuperAdmin: Bool
    var status: String? = nil
    /// `users/{uid}.formerUserIds` (invite placeholder ids), from `parseFormerUserIds`. A booking under one counts.
    var formerIds: [String]? = nil
}

/// The flags `labourBookingKind` reads (`LabourPerson` in the script).
nonisolated struct CanonicalLabourKindPerson: Codable, Equatable, Sendable {
    var isActive: Bool
    var isOperativeMode: Bool
    var isManager: Bool
    var isAdmin: Bool
    var isSuperAdmin: Bool
}

/// One person for `formerIdAliases`: the current id and the ids they had before.
nonisolated struct CanonicalFormerIdPerson: Codable, Equatable, Sendable {
    var id: String
    var formerIds: [String]
}

/// One roster profile (`RosterOperative` in the script).
nonisolated struct CanonicalUnbookedLabourOperative: Codable, Equatable, Sendable {
    var id: String
    var email: String
    var name: String
    var isActive: Bool
    var isPlaceholder: Bool
    var profileWeight: Int
}

/// One booking counted toward the standard day (`LabourBooking` in the script).
nonisolated struct CanonicalUnbookedLabourBooking: Codable, Equatable, Sendable {
    var personId: String
    var dayKey: String
    var kind: String
    var timeSlot: String?
    var workStart: String?
    var workEnd: String?
}

/// One holiday the unbooked scan can treat as cover (`LabourHoliday` in the script).
nonisolated struct CanonicalUnbookedLabourHoliday: Codable, Equatable, Sendable {
    var userId: String?
    var operativeId: String?
    var startDayKey: String
    var endDayKey: String
    var approved: Bool
}

/// Payload for `unbookedLabourRows` (`UnbookedLabourInput` in the script).
nonisolated struct CanonicalUnbookedLabourInput: Codable, Equatable, Sendable {
    var timeZone: String
    var startDayKey: String
    var endDayKey: String
    var includeWeekends: Bool
    var excludedUserIds: [String]
    var standardPaidHours: Double
    var saturdayCountsAsHours: Double
    var sundayCountsAsHours: Double
    var standardDayStart: String
    var standardDayEnd: String
    var breakWindowStart: String
    var breakWindowEnd: String
    var people: [CanonicalUnbookedLabourPerson]
    var operatives: [CanonicalUnbookedLabourOperative]
    var bookings: [CanonicalUnbookedLabourBooking]
    var holidays: [CanonicalUnbookedLabourHoliday]
    /// RULEBOOK 1.120.0 §5: the region's bank holidays (`OrganizationBankHolidays.dayKeys`); nobody is unbooked on
    /// one. Nil is none.
    var bankHolidayDayKeys: [String]? = nil
}

/// Payload for `unbookedLabourRowsOnDay`. The script sets the window to `dayKey`.
nonisolated struct CanonicalUnbookedLabourDayInput: Codable, Equatable, Sendable {
    var timeZone: String
    var dayKey: String
    var includeWeekends: Bool
    var excludedUserIds: [String]
    var standardPaidHours: Double
    var saturdayCountsAsHours: Double
    var sundayCountsAsHours: Double
    var standardDayStart: String
    var standardDayEnd: String
    var breakWindowStart: String
    var breakWindowEnd: String
    var people: [CanonicalUnbookedLabourPerson]
    var operatives: [CanonicalUnbookedLabourOperative]
    var bookings: [CanonicalUnbookedLabourBooking]
    var holidays: [CanonicalUnbookedLabourHoliday]
    /// RULEBOOK 1.120.0 §5: the region's bank holidays (`OrganizationBankHolidays.dayKeys`); nobody is unbooked on
    /// one. Nil is none.
    var bankHolidayDayKeys: [String]? = nil
}

/// The script's `WeekendPayrollSettings`, built from `OrgWeekendDayPayrollSettings` field for field.
nonisolated struct CanonicalWeekendPayroll: Codable, Hashable, Sendable {
    var allHoursAtMultiplierMode: Bool
    var allHoursMultiplier: Double
    var definedWindowStart: String?
    var definedWindowEnd: String?
    var countsAsStandardHours: Double?
    var outsideWindowMultiplier: Double
    var sameAsSaturday: Bool?
}

/// The script's `OrgPayrollTimePolicy`.
nonisolated struct CanonicalPayrollPolicy: Codable, Hashable, Sendable {
    var standardDayStart: String
    var standardDayEnd: String
    var unpaidBreakMinutes: Int
    var standardPaidHours: Double
    var breakWindowStart: String
    var breakWindowEnd: String
    var weekdayOutsideStandardMultiplier: Double
    var saturday: CanonicalWeekendPayroll
    var sunday: CanonicalWeekendPayroll
    var breakPaid: Bool
}

/// The booking fields `payrollHoursResult` reads.
nonisolated struct CanonicalPayrollBooking: Codable, Hashable, Sendable {
    var timeSlot: String
    var workStartTime: String?
    var workEndTime: String?
    var isBreakRemoved: Bool
    var otMultiplierOverride: Double?
}

nonisolated struct CanonicalPayrollHoursInput: Codable, Hashable, Sendable {
    var booking: CanonicalPayrollBooking
    var dayKey: String
    var policy: CanonicalPayrollPolicy
    var timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
}

nonisolated struct CanonicalPayrollSegment: Codable, Hashable, Sendable {
    let kind: String
    let clockStart: String?
    let clockEnd: String?
    let baseHours: Double
    let multiplier: Double
    let paidHours: Double
}

/// `payrollHoursResult`: standard hours, hours outside the window, their multiplier, and the weighted total.
nonisolated struct CanonicalPayrollHours: Codable, Hashable, Sendable {
    let totalPaidHours: Double
    let standardHours: Double
    let outsideHours: Double
    let outsideMultiplier: Double
    let segments: [CanonicalPayrollSegment]
    /// RULEBOOK 1.49.0 `payrollDayRateHours`: what a day rate is divided by for the standard part (a set-window weekend
    /// day's counts-as, else the weekday paid day) and for the overtime part (the weekday paid day). Nil from an older
    /// answer; optional so a strict decode never refuses one.
    var standardPartDayHours: Double? = nil
    var overtimePartDayHours: Double? = nil
}

/// One weekly-report pay line for `reportPayCell` / `reportPayTotal` (`ReportPayLineInput` in the script).
nonisolated struct CanonicalReportPayLine: Codable, Equatable, Sendable {
    var isPaye: Bool
    var pay: Double?
}

/// What a weekly-report pay cell shows (`ReportPayCell` in the script). `label` is `PAYE` for a PAYE line.
nonisolated struct CanonicalReportPayCell: Codable, Equatable, Sendable {
    let pay: Double?
    let label: String?
    let countsTowardPayTotal: Bool
}

/// One warning row for `sortWarningsByDate`. `dayKey` is the coverage day (`YYYY-MM-DD`), or blank when the row has no day.
nonisolated struct CanonicalWarningDateRow: Codable, Equatable, Sendable {
    var id: String
    var dayKey: String
}

/// One unbooked person-day (`UnbookedLabourRow` in the script).
nonisolated struct CanonicalUnbookedLabourRow: Codable, Equatable, Sendable {
    var id: String
    var operativeId: String
    var operativeName: String
    var userId: String?
    var personKey: String
    var dayKey: String
    var missingHours: Double
    var message: String
}

// MARK: - Daily Overview (RULEBOOK 1.118.0–1.121.3 §6, `dailyOverviewDay` / `dailyOverviewSettings`)

/// A JSON value carried through unchanged (the working-hours state, the viewer's permissions): the script reads it,
/// Swift never does. Plain transport, no rule.
nonisolated enum CanonicalJSONValue: Codable, Hashable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([CanonicalJSONValue])
    case object([String: CanonicalJSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([CanonicalJSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: CanonicalJSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// A JSON object or array from `JSONSerialization` (dictionaries, arrays, NSNumber, NSNull) as a value.
    static func from(_ any: Any?) -> CanonicalJSONValue? {
        guard let any, !(any is NSNull) else { return .null }
        guard JSONSerialization.isValidJSONObject([any]),
              let data = try? JSONSerialization.data(withJSONObject: [any]),
              let list = try? JSONDecoder().decode([CanonicalJSONValue].self, from: data) else { return nil }
        return list.first
    }
}

/// `dailyOverviewSettings(input)`: the organisation document as stored (Timestamps as `{ seconds, nanoseconds }`).
nonisolated struct CanonicalDailyOverviewSettingsInput: Encodable, Sendable {
    var organizationId: String?
    var liveOrganizationId: String
    var data: CanonicalJSONValue
    var dayKey: String
    var timeZone: String
    /// ISO-8601.
    var now: String
}

/// `DailyOverviewSettings`. The working hours are passed back to `dailyOverviewDay` untouched.
nonisolated struct CanonicalDailyOverviewSettings: Codable, Hashable, Sendable {
    var payrollPolicy: CanonicalJSONValue
    var includeWeekendsForUnbookedLabour: Bool
    var excludedUserIdsFromUnbookedWarnings: [String]
    var weekendCoverage: CanonicalJSONValue?
    var payrollPolicyState: CanonicalJSONValue?
}

/// `DailyOverviewDayInput`: plain JSON, day keys in the organisation zone, documents as the rulebook readers give them
/// (field names as `lib/canonical/dailyOverview.ts`). RULEBOOK 1.121.0 §6: a booking carries `date` (ISO-8601) or
/// `dateMs` (epoch ms, as the readers return it); a non-blank `date` wins. The app sends `dateMs`.
nonisolated struct CanonicalDailyOverviewDayInput: Codable, Hashable, Sendable {
    struct Job: Codable, Hashable, Sendable {
        var id: String
        var jobNumber: String
        var siteName: String
        var jobType: String?
        /// `projects` or `smallWorks`.
        var collection: String?
    }

    struct LabourBooking: Codable, Hashable, Sendable {
        var id: String
        var operativeId: String
        var projectId: String?
        /// ISO-8601 (web) or nil; `dateMs` is read when this is missing.
        var date: String? = nil
        var dateMs: Double? = nil
        var status: String?
        var timeSlot: String?
        /// "HH:mm" (a clock stored as an instant is turned into the organisation zone's "HH:mm" first).
        var workStartTime: String?
        var workEndTime: String?
        var isBreakRemoved: Bool?
        var otMultiplierOverride: Double?
    }

    struct PlaceBooking: Codable, Hashable, Sendable {
        var id: String
        var userId: String
        var date: String? = nil
        var dateMs: Double? = nil
        var timeSlot: String?
        var locationType: String?
        var locationId: String?
        var customLocationName: String?
        var workStartTime: String?
        var workEndTime: String?
        var isBreakRemoved: Bool?
        var otMultiplierOverride: Double?
    }

    struct SubcontractorBooking: Codable, Hashable, Sendable {
        var id: String
        var subcontractorId: String
        var projectId: String?
        var date: String? = nil
        var dateMs: Double? = nil
        var status: String?
        var timeSlot: String?
        var workStartTime: String?
        var workEndTime: String?
        var isBreakRemoved: Bool?
        var bookedContactIds: [String]?
        var bookedOperativeNames: [String]?
    }

    struct Holiday: Codable, Hashable, Sendable {
        var id: String
        var userId: String?
        var operativeId: String?
        var status: String?
        var timeSlot: String?
        var startDayKey: String?
        var endDayKey: String?
        var dayKeyTimeZone: String?
        var startDate: String?
        var endDate: String?
    }

    struct Permissions: Codable, Hashable, Sendable {
        var adminAccess: Bool?
        var manager: Bool?
        var operativeMode: Bool?
    }

    struct User: Codable, Hashable, Sendable {
        var id: String
        var email: String?
        var firstName: String?
        var surname: String?
        var lastName: String?
        var name: String?
        var displayName: String?
        var isActive: Bool?
        var passwordSet: Bool?
        var status: String?
        var role: String?
        var isSuperAdmin: Bool?
        var permissions: Permissions?
        var formerUserIds: [String]?
        var sameEmailUserIds: [String]?
        var ghost: Bool?
        var mobileNumber: String?
        var assignedManagerUserIds: [String]?
        var assignedManagerUserId: String?
        var hasNoLineManager: Bool?
    }

    struct Operative: Codable, Hashable, Sendable {
        var id: String
        var firstName: String?
        var lastName: String?
        var email: String?
        var isActive: Bool?
        var linkedUserId: String?
        var qualifications: [CanonicalJSONValue]?
        var qualificationCertificateURLs: [String: CanonicalJSONValue]?
        var qualificationExpiryDates: [String: CanonicalJSONValue]?
    }

    struct SubcontractorContact: Codable, Hashable, Sendable {
        var id: String
        var name: String
    }

    struct Subcontractor: Codable, Hashable, Sendable {
        var id: String
        var name: String
        var contacts: [SubcontractorContact]?
    }

    struct Settings: Codable, Hashable, Sendable {
        var payrollPolicy: CanonicalJSONValue?
        var payrollPolicyState: CanonicalJSONValue?
        var includeWeekendsForUnbookedLabour: Bool?
        var excludedUserIdsFromUnbookedWarnings: [String]?
        var weekendCoverage: CanonicalJSONValue?
        var bankHolidayDayKeys: [String]?
    }

    struct ViewerRole: Codable, Hashable, Sendable {
        var isSuperAdmin: Bool
        var isAdmin: Bool
        var isManager: Bool
        var isOperativeMode: Bool
    }

    struct ViewerToggles: Codable, Hashable, Sendable {
        var projects: Bool?
        var smallWorks: Bool?
    }

    /// `JobAccessViewer`.
    struct Viewer: Codable, Hashable, Sendable {
        var role: ViewerRole
        var toggles: ViewerToggles?
        var uid: String?
        var ids: [String]
        var email: String?
    }

    var dayKey: String
    /// ISO-8601.
    var now: String
    var timeZone: String
    var jobs: [Job]
    var bookings: [LabourBooking]
    var managerSiteBookings: [PlaceBooking]
    var holidays: [Holiday]
    var users: [User]
    var userIdAliases: [String: String]?
    var operatives: [Operative]
    var subcontractorBookings: [SubcontractorBooking]?
    var subcontractors: [Subcontractor]?
    var settings: Settings
    var viewer: Viewer?
    var enforcedReads: Bool?
}

/// `DailyOverviewDay`: rows name documents by id; every text is made by the script.
nonisolated struct CanonicalDailyOverviewDay: Codable, Hashable, Sendable {
    struct Cell: Codable, Hashable, Sendable {
        /// standard, split, otOnly or halfDay (`scheduleCellKind`).
        var tone: String
        var standardHours: Double
        var overtimeHours: Double
        var halfLabel: String?
    }

    struct BookingPart: Codable, Hashable, Sendable {
        var shift: String
        var times: String?
    }

    struct PersonRow: Codable, Hashable, Sendable {
        var id: String
        var personKey: String
        var name: String
        var initials: String
        var subtitle: String
        var pillText: String
        var hours: Double
        var bookedOperativeNames: [String]
        /// operative, manager or subcontractor.
        var kind: String
        var bookingId: String?
        var userId: String?
        var operativeId: String?
        var projectId: String?
        var locationType: String?
        var customLocationName: String?
        var timeSlotRaw: String?
        var workStartTime: String?
        var workEndTime: String?
        var otClockHours: Double?
        var otMultipliers: [Double]?
        var cellPaidHours: Double
        var cellOvertimeHours: Double
        var cell: Cell
        var cellSlot: String?
        var bookingParts: [BookingPart]
        /// RULEBOOK 1.120.0 §6 (owner decision 8 Dec, item 8): the row is in the overtime colour ("OT only" rows only).
        var overtimeColour: Bool
    }

    struct JobCard: Codable, Hashable, Sendable {
        var key: String
        var jobId: String?
        var jobNumber: String
        var siteName: String
        var isSmallWorks: Bool
        var bookingIds: [String]
        var people: [PersonRow]
        var peopleCount: Int
        var bookedHours: Double
        var bookedText: String
        var overtimeClockHours: Double
        var overtimeMultiplier: Double?
    }

    /// `DailyOverviewLeaveRow`: `id` is the leave record's id; `slotLabel` is `leaveHalfDayLabel` ("Full day",
    /// "AM 07:30–11:45").
    struct LeaveRow: Codable, Hashable, Sendable {
        var id: String
        var personName: String
        var slotLabel: String
    }

    struct CustomGroup: Codable, Hashable, Sendable {
        var name: String
        var bookingIds: [String]
    }

    struct OtherGroup: Codable, Hashable, Sendable {
        /// office, working_from_home or custom.
        var kind: String
        var name: String
        var rows: [PersonRow]
    }

    /// RULEBOOK 1.161.0 §6: one person of `unbookedNames`, in the same order, with the missing hours on their own.
    struct UnbookedRow: Codable, Hashable, Sendable {
        var personId: String
        var personKey: String
        var name: String
        var missingHours: Double
        var missingHoursText: String
        /// "Nothing booked" or "Not fully booked".
        var bookingText: String
    }

    var dayKey: String
    var dayLabel: String
    var isToday: Bool
    var isWeekday: Bool
    var labourHours: Double
    var standardWorkedHours: Double
    /// RULEBOOK 1.121.3: the three figures as Daily Overview prints them (`formatOverviewHours`), with no unit.
    var labourHoursText: String
    var standardWorkedHoursText: String
    var overtimeWorkedHoursText: String
    var overtimeWorkedHours: Double
    var overtimeBreakHours: Double
    var overtimeText: String?
    var overtimeMultiplier: Double
    var peopleCount: Int
    var jobsCount: Int
    var bookedPeopleCount: Int
    var unbookedCount: Int
    var unbookedNames: [String]
    var unbookedRows: [UnbookedRow]
    var leaveCoverRows: [CanonicalLeaveCoverageRow]
    var officeCount: Int
    var wfhCount: Int
    var onSiteCount: Int
    var officeBookingIds: [String]
    var wfhBookingIds: [String]
    var siteSurveyBookingIds: [String]
    var customGroups: [CustomGroup]
    var otherGroups: [OtherGroup]
    var siteSurveyRows: [PersonRow]
    var holidayIds: [String]
    /// RULEBOOK 1.121.3: the "Annual leave" rows, ready to show, in `holidayIds` order.
    var leaveRows: [LeaveRow]
    var jobCards: [JobCard]
    var empty: Bool
}

nonisolated enum CanonicalBusinessEngine {
    /// Organisation calendar in `organizationTimeZone(countryCode)` (RULEBOOK §1). Device time zone must not decide pay periods or warning windows.
    static var businessCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = OrganizationRulebookContext.timeZone
        calendar.locale = Locale(identifier: "en_GB")
        calendar.firstWeekday = 2
        return calendar
    }

    private static let scriptLock = NSLock()

    private static let context: JSContext? = {
        let source: String?
        if let url = Bundle.main.url(forResource: "canonical-business", withExtension: "js") {
            source = try? String(contentsOf: url, encoding: .utf8)
        } else {
            source = nil
        }
        guard let source, !source.isEmpty else { return nil }
        let context = JSContext()
        // 25 Nov crash (variation editor, build 18): `value.toString()` inside this handler can throw again, which
        // called this handler again, and so on until the app ran out of stack. While the error is read, a do-nothing
        // handler stands in, and the error is kept on the context so `evaluate` returns nil instead of a value.
        context?.exceptionHandler = { context, value in
            guard let context else { return }
            let handler = context.exceptionHandler
            context.exceptionHandler = { _, _ in }
            let text = value?.toString() ?? ""
            context.exception = value
            context.exceptionHandler = handler
            NSLog("Canonical business script error: %@", text)
        }
        context?.evaluateScript(source)
        return context
    }()

    static func coverageWindow(
        reference: Date,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier,
        clashLookaheadMode: String,
        clashLookaheadDays: Int,
        paymentRunMode: String,
        ranges: [(startDay: Int, endDay: Int)],
        recurringRunStartDay: String,
        recurringRunEndDay: String
    ) -> CanonicalCoverageWindow? {
        guard context != nil else { return nil }
        let payload = coverageWindowPayload(
            reference: reference,
            timeZone: timeZone,
            clashLookaheadMode: clashLookaheadMode,
            clashLookaheadDays: clashLookaheadDays,
            paymentRunMode: paymentRunMode,
            ranges: ranges,
            recurringRunStartDay: recurringRunStartDay,
            recurringRunEndDay: recurringRunEndDay
        )
        guard let result = callJSON("coverageWindow", arguments: [payload]) as? [String: Any],
              let start = result["startDayKey"] as? String,
              let end = result["endDayKey"] as? String,
              !start.isEmpty, !end.isEmpty else {
            return nil
        }
        // "Set number of days" with no usable N: the script used 7 days and says why (RULEBOOK §5).
        return CanonicalCoverageWindow(
            startDayKey: start,
            endDayKey: end,
            fallbackReason: result["fallbackReason"] as? String
        )
    }

    struct CanonicalPaymentRunRange: Codable, Equatable, Hashable, Sendable {
        var startDay: Int
        var endDay: Int
    }

    struct CanonicalWarningDetection: Codable, Equatable, Sendable {
        var detectClashes: Bool
        var clashLookaheadMode: String
        var clashLookaheadDays: Int
        var includeWeekendsForUnbookedLabour: Bool
        var excludedUserIdsFromUnbookedWarnings: [String]
    }

    /// Material catalogues seed only when the collection is empty. Qualification rows do not use this.
    static func starterCollectionShouldSeed(existingDocumentCount: Int) -> Bool? {
        decodeExpression(
            Bool.self,
            "ProjectPlannerCanonical.starterCollectionShouldSeed(\(existingDocumentCount))"
        )
    }

    /// Library codes that are not already document ids. A custom row does not count as the library.
    static func missingStarterQualificationCodes(existingDocumentIds: [String], libraryCodes: [String]) -> [String]? {
        guard let existing = jsonFragment(existingDocumentIds),
              let library = jsonFragment(libraryCodes) else { return nil }
        return decodeExpression(
            [String].self,
            "ProjectPlannerCanonical.missingStarterQualificationCodes(\(existing), \(library))"
        )
    }

    /// `startDate`/`endDate` when that pair is present, otherwise `startDay`/`endDay`. Empty input is 1–15 then 16–31.
    static func parsePaymentRunDateRanges(_ data: [String: Any]?) -> [CanonicalPaymentRunRange]? {
        let json = data.flatMap(jsonObjectFragment) ?? "null"
        return decodeExpression(
            [CanonicalPaymentRunRange].self,
            "ProjectPlannerCanonical.parsePaymentRunDateRanges(\(json))"
        )
    }

    /// Top-level `warningDetection`. Nil data is the script default (7 days, clashes on, weekends off).
    static func parseWarningDetection(_ data: [String: Any]?) -> CanonicalWarningDetection? {
        let json = data.flatMap(jsonObjectFragment) ?? "null"
        return decodeExpression(
            CanonicalWarningDetection.self,
            "ProjectPlannerCanonical.parseWarningDetection(\(json))"
        )
    }

    /// The map written to `organizations/{orgId}.warningDetection`. Not nested under `settings`.
    static func warningDetectionToFirestore(_ settings: CanonicalWarningDetection) -> [String: Any]? {
        guard let json = jsonFragment(settings) else { return nil }
        return objectDictionary("ProjectPlannerCanonical.warningDetectionToFirestore(\(json))")
    }

    struct CanonicalInvoicingSettings: Codable, Equatable, Sendable {
        var paymentRunMode: String
        var paymentDateMode: String
        var recurringRunStartDay: String
        var recurringRunEndDay: String
        var recurringPaymentDay: String
        var paymentRunDateRanges: [CanonicalPaymentRunRange]
        var paymentDates: [String]
        var noteToUsers: String
        /// Deadline and notify-at rows. Empty when this save has none; the script does not invent a day.
        var timesheetSubmission: [CanonicalTimesheetSubmissionEntry] = []
        /// Earlier payment-run windows. Empty when the document has none; a save must not invent a replacement.
        var paymentRunHistory: [CanonicalPaymentRunHistoryWindow] = []
    }

    struct CanonicalPaymentRunHistoryWindow: Codable, Equatable, Hashable, Sendable {
        var paymentRunMode: String
        var ranges: [CanonicalPaymentRunRange]
        var recurringRunStartDay: String
        var recurringRunEndDay: String
        var recordedAtDayKey: String
    }

    struct CanonicalTimesheetPeriod: Codable, Equatable, Hashable, Sendable {
        var startDayKey: String
        var endDayKey: String
    }

    struct CanonicalSelectableTimesheetPeriod: Codable, Equatable, Sendable {
        var startDayKey: String
        var endDayKey: String
        var source: String
    }

    struct CanonicalTimesheetStatusFields: Codable, Equatable, Sendable {
        var operativeSignedAtMs: Double?
        var operativeSignedByName: String
        var operativeSignatureImageBase64: String
        var managerSignedAtMs: Double?
        var managerSignedByName: String
        var managerSignedByUserId: String
        var managerSignatureImageBase64: String
        var exportedAtMs: Double?
    }

    struct CanonicalTimesheetSignOffFields: Codable, Equatable, Sendable {
        var operativeSignedAtMs: Double?
        var operativeSignedByName: String?
        var operativeSignatureImageBase64: String?
        var managerSignedAtMs: Double?
        var managerSignedByName: String?
        var managerSignedByUserId: String?
        var managerSignatureImageBase64: String?
        var approvedAtMs: Double?
        var approvedByName: String?
    }

    struct CanonicalTimesheetExportFields: Codable, Equatable, Sendable {
        var exportedAtMs: Double?
    }

    struct CanonicalTimesheetPeriodWrite: Codable, Equatable, Sendable {
        var userId: String
        var weekStartKey: String
        var weekEndKey: String
    }

    struct CanonicalTimesheetPaymentRunWindow: Codable, Equatable, Sendable {
        var paymentRunMode: String
        var ranges: [CanonicalPaymentRunRange]
        var recurringRunStartDay: String
        var recurringRunEndDay: String
    }

    struct CanonicalTimesheetSubmissionListInput: Codable, Equatable, Sendable {
        var paymentRunMode: String
        var paymentDates: [String]
        var recurringPaymentDay: String
        var timesheetSubmission: [CanonicalTimesheetSubmissionEntry]?
        var paymentRunDateRanges: [CanonicalPaymentRunRange]?
    }

    struct CanonicalTimesheetNoticeCopyInput: Codable, Equatable, Sendable {
        var mode: String
        var deadlineDay: Int?
        var paymentDay: Int?
        var deadlineWeekday: String?
        var paymentWeekday: String?
        var deadlineHour: Int?
        var deadlineMinute: Int?
    }

    /// `startDate`/`endDate` when that pair is present, otherwise `startDay`/`endDay`. Missing ranges are 1–15 and 16–31.
    static func parseInvoicing(_ data: [String: Any]?) -> CanonicalInvoicingSettings? {
        let json = data.flatMap(jsonObjectFragment) ?? "null"
        return decodeExpression(
            CanonicalInvoicingSettings.self,
            "ProjectPlannerCanonical.parseInvoicing(\(json))"
        )
    }

    /// Both day-field pairs on every payment-run row, plus the rest of the invoicing map web writes.
    static func invoicingToFirestore(_ settings: CanonicalInvoicingSettings) -> [String: Any]? {
        guard let json = jsonFragment(settings) else { return nil }
        return objectDictionary("ProjectPlannerCanonical.invoicingToFirestore(\(json))")
    }

    static func paymentRunRangeToFirestore(startDay: Int, endDay: Int) -> [String: Any]? {
        objectDictionary("ProjectPlannerCanonical.paymentRunRangeToFirestore({ startDay: \(startDay), endDay: \(endDay) })")
    }

    /// `startDate`/`endDate` when that pair is a day 1–31, otherwise `startDay`/`endDay`. Nil when neither pair is set.
    static func normalizePaymentRunRange(
        startDay: Int,
        endDay: Int,
        startDate: Int? = nil,
        endDate: Int? = nil
    ) -> CanonicalPaymentRunRange? {
        var fields = ["startDay: \(startDay)", "endDay: \(endDay)"]
        if let startDate {
            fields.append("startDate: \(startDate)")
        }
        if let endDate {
            fields.append("endDate: \(endDate)")
        }
        return decodeExpression(
            CanonicalPaymentRunRange.self,
            "ProjectPlannerCanonical.normalizePaymentRunRange({ \(fields.joined(separator: ", ")) })"
        )
    }

    /// `1st`, `2nd`, `11th`. Empty when the script does not treat the number as a day of the month.
    static func monthDayOrdinal(_ day: Int) -> String? {
        decodeExpression(String.self, "ProjectPlannerCanonical.monthDayOrdinal(\(day))")
    }

    /// `nil` when the script accepts the settings. A string is the reason to refuse the save.
    static func validateInvoicingSettings(_ settings: CanonicalInvoicingSettings) -> String? {
        guard let json = jsonFragment(settings) else {
            return "Could not check these payment run settings."
        }
        guard let value = evaluate("JSON.stringify(ProjectPlannerCanonical.validateInvoicingSettings(\(json)))"),
              value.isString,
              let text = value.toString() else {
            return "Could not check these payment run settings."
        }
        if text == "null" { return nil }
        guard let data = text.data(using: .utf8),
              let message = try? JSONDecoder().decode(String.self, from: data),
              !message.isEmpty else {
            return "Could not check these payment run settings."
        }
        return message
    }

    /// `organizations/{orgId}.name`, then leftover aliases. Empty string means the name is missing. Nil when the script did not run.
    static func parseOrganizationName(_ data: [String: Any]?) -> String? {
        let json = data.flatMap(jsonObjectFragment) ?? "null"
        return decodeExpression(String.self, "ProjectPlannerCanonical.parseOrganizationName(\(json))")
    }

    /// The `{ name }` map. Nil when the script did not run — do not invent another name field.
    static func organizationNameToFirestore(_ name: String) -> [String: Any]? {
        guard let json = jsonObjectFragment(name) else { return nil }
        return objectDictionary("ProjectPlannerCanonical.organizationNameToFirestore(\(json))")
    }

    /// `{ name }` only when `nextName` is non-empty. A blank returns `{}` so a saved name stays. Nil when the script did not run.
    static func organizationNameWriteFields(_ nextName: String, existingName: String?) -> [String: Any]? {
        guard let nextJSON = jsonObjectFragment(nextName) else { return nil }
        let existingJSON = existingName.flatMap(jsonObjectFragment) ?? "null"
        return objectDictionary("ProjectPlannerCanonical.organizationNameWriteFields(\(nextJSON), \(existingJSON))")
    }

    /// First non-empty candidate. Nil when the script did not run.
    static func coalesceOrganizationName(_ candidates: [String?]) -> String? {
        let fragments = candidates.map { jsonObjectFragment($0 ?? "") ?? "\"\"" }
        return decodeExpression(
            String.self,
            "ProjectPlannerCanonical.coalesceOrganizationName(\(fragments.joined(separator: ", ")))"
        )
    }

    /// On-screen label. Nil when the script did not run.
    static func displayOrganizationName(_ name: String?, fallback: String = "Organisation") -> String? {
        let nameJSON = jsonObjectFragment(name ?? "") ?? "\"\""
        guard let fallbackJSON = jsonObjectFragment(fallback) else { return nil }
        return decodeExpression(
            String.self,
            "ProjectPlannerCanonical.displayOrganizationName(\(nameJSON), \(fallbackJSON))"
        )
    }

    /// Days-covered 1–31 strip. True only for `date_ranges`. Nil when the script did not run.
    static func paymentRunShowsMonthCoverage(_ settings: CanonicalInvoicingSettings) -> Bool? {
        guard let json = jsonFragment(settings) else { return nil }
        return decodeExpression(Bool.self, "ProjectPlannerCanonical.paymentRunShowsMonthCoverage(\(json))")
    }

    struct CanonicalMaterialCutOffClock: Codable, Equatable, Hashable, Sendable {
        var materialOrderCutOff: Bool
        var materialCutOffHour: Int
        var materialCutOffMinute: Int
        var materialCutOffOnSaturday: Bool
        var materialCutOffOnSunday: Bool
    }

    /// Organisation `settings.materialCutOff`. Nil when the script did not answer — do not invent 16:00 here.
    static func parseMaterialCutOff(_ data: [String: Any]?) -> CanonicalMaterialCutOffClock? {
        let json = data.flatMap(jsonObjectFragment) ?? "null"
        return decodeExpression(
            CanonicalMaterialCutOffClock.self,
            "ProjectPlannerCanonical.parseMaterialCutOff(\(json))"
        )
    }

    /// Organisation map only. A user-pref hour on another key is ignored. Nil when the script did not answer.
    static func resolveMaterialCutOffClock(_ input: [String: Any]) -> CanonicalMaterialCutOffClock? {
        guard let json = jsonObjectFragment(input) else { return nil }
        return decodeExpression(
            CanonicalMaterialCutOffClock.self,
            "ProjectPlannerCanonical.resolveMaterialCutOffClock(\(json))"
        )
    }

    static func materialCutOffClockMinutes(_ clock: CanonicalMaterialCutOffClock) -> Int? {
        decode(Int.self, function: "materialCutOffClockMinutes", arguments: [clock])
    }

    static func formatMaterialCutOffClock(_ clock: CanonicalMaterialCutOffClock) -> String? {
        decode(String.self, function: "formatMaterialCutOffClock", arguments: [clock])
    }

    /// The `settings.materialCutOff` map. Nil when the script did not answer — do not write a hand-built clock.
    static func materialCutOffToFirestore(_ prefs: CanonicalMaterialCutOffClock) -> [String: Any]? {
        guard let json = jsonFragment(prefs) else { return nil }
        return objectDictionary("ProjectPlannerCanonical.materialCutOffToFirestore(\(json))")
    }

    /// Last day unbooked labour is checked on. RULEBOOK §5: in Full week, Saturday and Sunday are added for
    /// unbooked labour only when "Include weekends" is on; the coverage window itself stays Monday–Friday.
    /// The weekend days are the script's: `clashScanDays` for the week of `coverageEnd`, with every weekend
    /// day counted as booked. `unbookedLabourRows` itself skips weekends when the toggle is off.
    /// Kept for `WarningScanCanonicalTests`; the app's scan window now uses `unbookedScanDays` (rulebook 1.2.0).
    static func unbookedLabourWindowEnd(
        coverageEnd: Date,
        clashLookaheadMode: String,
        includeWeekends: Bool,
        calendar: Calendar = businessCalendar
    ) -> Date {
        let end = calendar.startOfDay(for: coverageEnd)
        guard includeWeekends, clashLookaheadMode == WarningClashLookaheadMode.endOfWorkingWeek.rawValue,
              let days = clashScanDays(
                reference: end,
                timeZone: calendar.timeZone.identifier,
                clashLookaheadMode: clashLookaheadMode,
                clashLookaheadDays: 7,
                paymentRunMode: "",
                ranges: [],
                recurringRunStartDay: "",
                recurringRunEndDay: "",
                bookedDayKeys: nil
              ),
              let last = date(fromDayKey: days.endDayKey, calendar: calendar) else {
            return end
        }
        return max(end, last)
    }

    /// Warning scan bounds from the shared script (`coverageWindow`). Today only if the script is missing.
    static func warningBounds(
        detection: OrgWarningDetectionSettings,
        invoicing: OrganizationInvoicingSettings,
        reference: Date = Date()
    ) -> (start: Date, end: Date) {
        let calendar = businessCalendar
        let ranges = invoicing.paymentRunDateRanges.map { (startDay: $0.startDay, endDay: $0.endDay) }
        if let window = coverageWindow(
            reference: reference,
            clashLookaheadMode: detection.clashLookaheadMode.rawValue,
            clashLookaheadDays: detection.clashLookaheadDays,
            paymentRunMode: invoicing.paymentRunMode.rawValue,
            ranges: ranges,
            recurringRunStartDay: invoicing.recurringRunStartDay.rawValue,
            recurringRunEndDay: invoicing.recurringRunEndDay.rawValue
        ),
           let start = date(fromDayKey: window.startDayKey, calendar: calendar),
           let end = date(fromDayKey: window.endDayKey, calendar: calendar) {
            return (start, end)
        }
        // No Swift calendar of its own: without the script the scan is today only.
        let today = calendar.startOfDay(for: reference)
        return (today, today)
    }

    /// JSON array returned by a canonical row function. Nil means the script did not run.
    static func objectRows(function: String, payload: [String: Any]) -> [[String: Any]]? {
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8),
              let value = evaluate("ProjectPlannerCanonical.\(function)(\(json))"),
              let raw = value.toArray() else {
            return nil
        }
        return raw.compactMap { item -> [String: Any]? in
            if let dict = item as? [String: Any] { return dict }
            guard let dict = item as? NSDictionary else { return nil }
            var out: [String: Any] = [:]
            for key in dict.allKeys {
                guard let name = key as? String, let value = dict[name] else { continue }
                out[name] = value
            }
            return out
        }
    }

    // MARK: - Standard day, AM and PM

    /// The organisation's AM and PM halves. Break-anchored when the unpaid break sits inside the
    /// day with at least an hour on each side; otherwise the wall-clock midpoint. Nil only when the
    /// script did not load. Memoised per distinct input because clash and sort loops call it often.
    static func halfDayWindows(_ input: CanonicalStandardDayInput) -> CanonicalHalfDayWindows? {
        halfDayMemo.value(for: input) {
            decode(CanonicalHalfDayWindows.self, function: "halfDayWindows", arguments: [input])
        }
    }

    /// The organisation's standard day, 07:30–16:00 when the stored pair is unparsable or inverted.
    static func standardDayWindow(_ input: CanonicalStandardDayInput) -> CanonicalMinuteInterval? {
        halfDayWindows(input)?.day
    }

    /// The unpaid break as set (12:00–12:30 for a field never set). Nil when the pair is not a window.
    static func standardBreakWindow(_ input: CanonicalStandardDayInput) -> CanonicalMinuteInterval? {
        decode(CanonicalMinuteInterval.self, function: "standardBreakWindow", arguments: [input])
    }

    /// `FULL_DAY`, `AM`, `PM`, `CUSTOM`, `EVENING`, `OVERTIME`, or `UNKNOWN` for any stored slot spelling.
    static func namedSlotKind(_ timeSlot: String?) -> String {
        decode(String.self, function: "namedSlotKind", arguments: [timeSlot]) ?? "UNKNOWN"
    }

    /// The clock interval a booking occupies. Explicit times win; named slots use the day and its
    /// halves; evening and overtime follow the day. Nil when the script has no interval for it.
    static func slotInterval(
        timeSlot: String?,
        workStartTime: String?,
        workEndTime: String?,
        day: CanonicalStandardDayInput
    ) -> CanonicalMinuteInterval? {
        let booking = SlotIntervalBooking(timeSlot: timeSlot, workStartTime: workStartTime, workEndTime: workEndTime)
        return slotIntervalMemo.value(for: SlotIntervalKey(booking: booking, day: day)) {
            decode(CanonicalMinuteInterval.self, function: "slotInterval", arguments: [booking, day])
        }
    }

    /// Sorted, merged copy of the intervals. Touching intervals join.
    static func mergeMinuteIntervals(_ intervals: [CanonicalMinuteInterval]) -> [CanonicalMinuteInterval]? {
        decode([CanonicalMinuteInterval].self, function: "mergeMinuteIntervals", arguments: [intervals])
    }

    /// The parts of `window` none of `covered` reaches.
    static func subtractMinuteIntervals(
        _ window: CanonicalMinuteInterval,
        covered: [CanonicalMinuteInterval]
    ) -> [CanonicalMinuteInterval]? {
        decode([CanonicalMinuteInterval].self, function: "subtractMinuteIntervals", arguments: [window, covered])
    }

    // MARK: - Annual leave against bookings

    /// Leave-clash and half-day-cover rows for approved leave inside the window.
    static func leaveCoverageRows(_ input: CanonicalLeaveCoverageInput) -> [CanonicalLeaveCoverageRow]? {
        decode([CanonicalLeaveCoverageRow].self, function: "leaveCoverageRows", arguments: [input])
    }

    /// Unbooked people inside the window. Saturday and Sunday are included only when `includeWeekends` is true.
    static func unbookedLabourRows(_ input: CanonicalUnbookedLabourInput) -> [CanonicalUnbookedLabourRow]? {
        decode([CanonicalUnbookedLabourRow].self, function: "unbookedLabourRows", arguments: [input])
    }

    /// The same rows as `unbookedLabourRows` for one London day. Not a second person loop.
    static func unbookedLabourRowsOnDay(_ input: CanonicalUnbookedLabourDayInput) -> [CanonicalUnbookedLabourRow]? {
        decode([CanonicalUnbookedLabourRow].self, function: "unbookedLabourRowsOnDay", arguments: [input])
    }

    /// RULEBOOK 1.118.0–1.121.3 §6: Daily Overview's whole day (`dailyOverviewDay`). Plain JSON in and out; nil when the
    /// script did not answer. Build the input with `DailyOverviewInput`.
    static func dailyOverviewDay(_ input: CanonicalDailyOverviewDayInput) -> CanonicalDailyOverviewDay? {
        decode(CanonicalDailyOverviewDay.self, function: "dailyOverviewDay", arguments: [input])
    }

    /// RULEBOOK 1.118.0 §6: the day's settings from the organisation document (`dailyOverviewSettings`); nil while the
    /// open organisation's document is not loaded (keep what you had).
    static func dailyOverviewSettings(_ input: CanonicalDailyOverviewSettingsInput) -> CanonicalDailyOverviewSettings? {
        decode(CanonicalDailyOverviewSettings.self, function: "dailyOverviewSettings", arguments: [input])
    }

    /// RULEBOOK 1.121.3 §6 `formatOverviewHours(hours)`: hours as Daily Overview prints them, no unit ("8", "7.5",
    /// "7.27"). Nil when the script did not answer.
    static func formatOverviewHours(_ hours: Double) -> String? {
        callJSON("formatOverviewHours", arguments: [hours]) as? String
    }

    /// RULEBOOK 1.121.3 §23 `homeHeaderDayLabel(atMs, timeZone)`: Home's date line, the organisation's day in fixed
    /// English words ("Tuesday 8 Dec"). Nil when the script did not answer.
    static func homeHeaderDayLabel(atMs: Double, timeZone: String) -> String? {
        callJSON("homeHeaderDayLabel", arguments: [atMs, timeZone]) as? String
    }

    /// `formatClockMinutes(minutes)`: minutes after midnight as "HH:mm" ("07:30"). Nil when the script did not answer.
    static func formatClockMinutes(_ minutes: Int) -> String? {
        callJSON("formatClockMinutes", arguments: [minutes]) as? String
    }

    /// True when a booking with this stored status fills its day (confirmed, tentative, pending, completed).
    /// Nil when the script did not answer.
    static func bookingOccupiesDay(_ status: String) -> Bool? {
        decode(Bool.self, function: "bookingOccupiesDay", arguments: [status])
    }

    /// `"operative"`, `"manager"`, or nil when the person is not bookable labour (inactive, or no role flags).
    /// Nil also when the script did not answer.
    static func labourBookingKind(_ person: CanonicalLabourKindPerson) -> String? {
        guard let json = jsonFragment(person) else { return nil }
        let kind = decodeExpression(String.self, "(ProjectPlannerCanonical.labourBookingKind(\(json)) || '')")
        return kind?.isEmpty == false ? kind : nil
    }

    /// Former id → current id, so a booking stored under an invite placeholder names the person now.
    static func formerIdAliases(_ people: [CanonicalFormerIdPerson]) -> [String: String]? {
        decode([String: String].self, function: "formerIdAliases", arguments: [people])
    }

    /// `formerUserIds` from a users document: strings only, trimmed, unique. Nil when the script did not answer.
    /// `raw` is the stored field as Firestore returned it.
    static func parseFormerUserIds(_ raw: Any?) -> [String]? {
        let payload: [String: Any] = ["formerUserIds": raw ?? NSNull()]
        guard JSONSerialization.isValidJSONObject(payload),
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let json = String(data: data, encoding: .utf8) else {
            // Not JSON (for example a Timestamp in the array): the script still drops anything that is not a string.
            let strings = (raw as? [Any])?.compactMap { $0 as? String } ?? []
            return decode([String].self, function: "parseFormerUserIds", arguments: [["formerUserIds": strings]])
        }
        return decodeExpression([String].self, "ProjectPlannerCanonical.parseFormerUserIds(\(json))")
    }

    // MARK: - Bank holidays of a region (§4.1)

    /// RULEBOOK 1.121.0 §4.1 `bankHolidaysForRegion(rows, region)`: the region's bank holidays from one country's raw
    /// Nager rows (passed unchanged), one per day, sorted. `region` is the organisation's region value (bare `GB` / `UK`
    /// = every nation, 1.121.5). Nil when the script did not answer.
    nonisolated static func bankHolidaysForRegion(nagerRows: [[String: Any]], region: String) -> [(dayKey: String, name: String)]? {
        guard let rows = callJSON("bankHolidaysForRegion", arguments: [nagerRows, region]) as? [[String: Any]] else { return nil }
        return rows.compactMap { row in
            guard let dayKey = row["dayKey"] as? String, !dayKey.isEmpty else { return nil }
            return (dayKey, row["name"] as? String ?? "")
        }
    }

    /// RULEBOOK 1.121.0 §4.1 `bankHolidayDayKeysForRegion(rows, region)`: the day keys of `bankHolidaysForRegion`.
    nonisolated static func bankHolidayDayKeysForRegion(nagerRows: [[String: Any]], region: String) -> [String]? {
        callJSON("bankHolidayDayKeysForRegion", arguments: [nagerRows, region]) as? [String]
    }

    // MARK: - Booking documents and booking people

    /// One operative booking as `parseBookingDocument` reads it. Dates are milliseconds.
    struct CanonicalParsedBooking: Codable, Equatable, Sendable {
        var id: String
        var operativeId: String
        var projectId: String
        var dateMs: Double
        var timeSlot: String
        var status: String
        var bookedBy: String
        var notes: String
        var isBreakRemoved: Bool
        var workStartTime: String?
        var workEndTime: String?
        var otMultiplierOverride: Double?
        var bookingGroupId: String?
        var createdAtMs: Double?
        var updatedAtMs: Double?
        /// RULEBOOK 1.98.0 `restoredFrom` (only on a booking a reviewer's Cancel changes re-created).
        var restoredFrom: String? = nil
        /// RULEBOOK 1.138.1 `bookedByUserId`: the account that made the booking.
        var bookedByUserId: String? = nil
    }

    /// One manager site booking as `parseManagerSiteBookingDocument` reads it. Dates are milliseconds.
    struct CanonicalParsedManagerSiteBooking: Codable, Equatable, Sendable {
        var id: String
        var userId: String
        var dateMs: Double
        var timeSlot: String
        var locationType: String
        var locationId: String?
        var customLocationName: String?
        var workStartTime: String?
        var workEndTime: String?
        var isBreakRemoved: Bool
        var bookingGroupId: String?
        var createdAtMs: Double?
        var updatedAtMs: Double?
        /// RULEBOOK 1.98.0 `restoredFrom` (only on a booking a reviewer's Cancel changes re-created).
        var restoredFrom: String? = nil
        /// RULEBOOK 1.138.1 `bookedByUserId`: the account that made the booking.
        var bookedByUserId: String? = nil
    }

    /// Reads many booking documents in one script call. `documents` are `["id": docId, "data": json]` with
    /// Timestamps already turned into `{ seconds, nanoseconds }`. A document the rulebook refuses is absent
    /// from the result, as on web. Nil when the script did not answer.
    static func parseBookingDocuments(_ documents: [[String: Any]]) -> [CanonicalParsedBooking]? {
        guard let json = jsonArrayText(documents) else { return nil }
        return decodeExpression(
            [CanonicalParsedBooking].self,
            "(\(json)).map(function(d){var r=ProjectPlannerCanonical.parseBookingDocument(d.id,d.data);return r.ok?r.booking:null;}).filter(function(b){return b;})"
        )
    }

    /// Manager site bookings in one script call, same shape as `parseBookingDocuments`.
    static func parseManagerSiteBookingDocuments(_ documents: [[String: Any]]) -> [CanonicalParsedManagerSiteBooking]? {
        guard let json = jsonArrayText(documents) else { return nil }
        return decodeExpression(
            [CanonicalParsedManagerSiteBooking].self,
            "(\(json)).map(function(d){var r=ProjectPlannerCanonical.parseManagerSiteBookingDocument(d.id,d.data);return r.ok?r.booking:null;}).filter(function(b){return b;})"
        )
    }

    private static func jsonArrayText(_ value: [[String: Any]]) -> String? {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value),
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    /// A roster person for `resolveBookingPerson` and `bookingIdsForAccount`.
    struct CanonicalBookingPersonAccount: Codable, Equatable, Hashable, Sendable {
        var id: String
        var email: String?
        var formerIds: [String]?
        var aliasIds: [String]?
    }

    struct CanonicalBookingPersonOperative: Codable, Equatable, Hashable, Sendable {
        var id: String
        var email: String?
    }

    struct CanonicalBookingPersonInput: Codable, Equatable, Hashable, Sendable {
        var accounts: [CanonicalBookingPersonAccount]
        var operatives: [CanonicalBookingPersonOperative]
    }

    struct CanonicalResolvedBookingPerson: Codable, Equatable, Sendable {
        var accountId: String?
        var operativeId: String?
        var email: String?
    }

    /// The account and catalogue row a stored booking `operativeId` names. Nil when the script did not answer.
    static func resolveBookingPerson(_ operativeId: String, _ input: CanonicalBookingPersonInput) -> CanonicalResolvedBookingPerson? {
        decode(CanonicalResolvedBookingPerson.self, function: "resolveBookingPerson", arguments: [operativeId, input])
    }

    /// A large argument encoded once and kept in the script context as JSON text, for a rule asked many times with it
    /// (owner, 8 Dec: Warnings load speed; a 300-person roster was encoded and compiled again for every person asked).
    /// Each call still gives the rule a fresh copy (`JSON.parse`), exactly what passing the value itself gave it.
    /// Removed from the context when released.
    nonisolated final class HeldScriptArgument: @unchecked Sendable {
        fileprivate let globalNameJSON: String

        init?(_ value: Encodable) {
            guard let json = CanonicalBusinessEngine.jsonFragment(value),
                  let text = CanonicalBusinessEngine.jsonObjectFragment(json) else { return nil }
            let name = "__ppHeldArgument_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            guard let nameJSON = CanonicalBusinessEngine.jsonObjectFragment(name),
                  CanonicalBusinessEngine.evaluate("globalThis[\(nameJSON)] = \(text); true")?.toBool() == true else { return nil }
            globalNameJSON = nameJSON
        }

        deinit {
            _ = CanonicalBusinessEngine.evaluate("delete globalThis[\(globalNameJSON)]; true")
        }

        fileprivate var expression: String { "JSON.parse(globalThis[\(globalNameJSON)])" }
    }

    /// `resolveBookingPerson(operativeId, input)` with the input held once (`HeldScriptArgument`). Same rule, same answer.
    static func resolveBookingPerson(_ operativeId: String, held input: HeldScriptArgument) -> CanonicalResolvedBookingPerson? {
        guard let id = jsonFragment(operativeId) else { return nil }
        return decodeExpression(CanonicalResolvedBookingPerson.self, "ProjectPlannerCanonical.resolveBookingPerson(\(id), \(input.expression))")
    }

    /// `bookingPersonKey(operativeId, input)` with the input held once (`HeldScriptArgument`). Same rule, same answer.
    static func bookingPersonKey(_ operativeId: String, held input: HeldScriptArgument) -> String? {
        guard let id = jsonFragment(operativeId) else { return nil }
        return decodeExpression(String.self, "ProjectPlannerCanonical.bookingPersonKey(\(id), \(input.expression))")
    }

    struct CanonicalRemovableBooking: Codable, Equatable, Sendable {
        var id: String
        var operativeId: String
        var dateMs: Double
    }

    private struct CanonicalPersonDeleteInput: Codable, Sendable {
        var bookings: [CanonicalRemovableBooking]
        var operativeIds: [String]
        var nowIso: String
        var timeZone: String
    }

    /// Booking ids to remove when a person is deleted: theirs, dated today or later in the organisation zone.
    /// Past bookings stay as history, and names are never matched. Nil when the script did not answer.
    static func bookingsToRemoveOnOperativeDelete(
        _ bookings: [CanonicalRemovableBooking],
        operativeIds: [String],
        now: Date
    ) -> [String]? {
        decode([String].self, function: "bookingsToRemoveOnOperativeDelete", arguments: [CanonicalPersonDeleteInput(
            bookings: bookings,
            operativeIds: operativeIds,
            nowIso: ISO8601DateFormatter().string(from: now),
            timeZone: businessCalendar.timeZone.identifier
        )])
    }

    /// Every stored id that names the same person as `operativeId`. Nil when the script did not answer.
    static func bookingIdsForPerson(_ operativeId: String, _ input: CanonicalBookingPersonInput) -> [String]? {
        decode([String].self, function: "bookingIdsForPerson", arguments: [operativeId, input])
    }

    /// One grouping key per person (`account:…`, `operative:…` or `id:…`), so a re-added person's bookings under an
    /// old and a new id land together. Nil when the script did not answer.
    static func bookingPersonKey(_ operativeId: String, _ input: CanonicalBookingPersonInput) -> String? {
        decode(String.self, function: "bookingPersonKey", arguments: [operativeId, input])
    }

    /// Every stored `operativeId` this account's bookings may carry. Nil when the script did not answer.
    static func bookingIdsForAccount(
        _ account: CanonicalBookingPersonAccount,
        operatives: [CanonicalBookingPersonOperative]
    ) -> [String]? {
        decode([String].self, function: "bookingIdsForAccount", arguments: [account, operatives])
    }

    /// `oldest` or `newest`. A missing or unrecognised value is `oldest`. Nil when the script did not answer.
    static func parseWarningsSortDirection(_ value: String?) -> String? {
        decode(String.self, function: "parseWarningsSortDirection", arguments: [value])
    }

    /// Reorders by coverage `dayKey`. Nil when the script did not answer — keep the current order.
    static func sortWarningsByDate(_ rows: [CanonicalWarningDateRow], direction: String) -> [CanonicalWarningDateRow]? {
        decode([CanonicalWarningDateRow].self, function: "sortWarningsByDate", arguments: [rows, direction])
    }

    // MARK: - Session organisation

    /// This device's UserDefaults key. Web uses `pp.webActiveOrg:{userId}` and the two may differ.
    static var iosSessionOrganizationStorageKey: String? {
        constant("IOS_SESSION_ORGANIZATION_STORAGE_KEY", as: String.self)
    }

    static func webSessionOrganizationStorageKey(userId: String) -> String? {
        decode(String.self, function: "webSessionOrganizationStorageKey", arguments: [userId])
    }

    /// False for the same account signing out. True only when a different uid is about to use this device.
    static func shouldClearRememberedOrganization(signedOutUserId: String?, nextUserId: String?) -> Bool? {
        decode(
            Bool.self,
            function: "shouldClearRememberedOrganization",
            arguments: [CanonicalRememberedOrganizationClearInput(
                signedOutUserId: signedOutUserId,
                nextUserId: nextUserId
            )]
        )
    }

    static func rememberedOrganizationSurvivesSignOut() -> Bool? {
        decode(Bool.self, function: "rememberedOrganizationSurvivesSignOut", arguments: [])
    }

    /// Company to open before membership reads finish. Nil when the script did not answer.
    static func provisionalOrganizationId(
        explicitOrganizationId: String?,
        rememberedOrganizationId: String?,
        documentOrganizationId: String?
    ) -> String? {
        decode(
            String.self,
            function: "provisionalOrganizationId",
            arguments: [CanonicalProvisionalOrganizationInput(
                explicitOrganizationId: explicitOrganizationId,
                rememberedOrganizationId: rememberedOrganizationId,
                documentOrganizationId: documentOrganizationId
            )]
        )
    }

    /// `allowed`, `denied`, or `unknown`. Nil when the script did not answer.
    static func orgAccessProbeFromReads(
        orgRead: String,
        membershipRead: String,
        listed: Bool,
        isCreator: Bool
    ) -> String? {
        decode(
            String.self,
            function: "orgAccessProbeFromReads",
            arguments: [CanonicalOrgAccessProbeInput(
                orgRead: orgRead,
                membershipRead: membershipRead,
                listed: listed,
                isCreator: isCreator
            )]
        )
    }

    /// A thrown read, including timeout and permission-denied, is `unknown`.
    static func accessProbeFromReadError() -> String? {
        decode(String.self, function: "accessProbeFromReadError", arguments: [Optional<String>.none])
    }

    /// `ProjectPlannerCanonical.hasAccess(billing, now)`.
    /// Nil billing is the script's missing map. Grace, cancel-at-period-end, and closed statuses stay in the script.
    static func hasAccess(billing: [String: Any]?, now: Date = Date()) -> Bool? {
        let json: String
        if let billing {
            guard let fragment = jsonObjectFragment(billing) else { return nil }
            json = fragment
        } else {
            json = "null"
        }
        let nowMs = Int64((now.timeIntervalSince1970 * 1000).rounded())
        return decodeExpression(
            Bool.self,
            "ProjectPlannerCanonical.hasAccess(\(json), \(nowMs))"
        )
    }

    /// Nil when the script did not answer. An empty `organizationId` is not a company to invent.
    static func chooseSessionOrganization(
        explicitOrganizationId: String?,
        rememberedOrganizationId: String?,
        documentOrganizationId: String?,
        probes: [String: String]
    ) -> CanonicalSessionOrganizationChoice? {
        decode(
            CanonicalSessionOrganizationChoice.self,
            function: "chooseSessionOrganization",
            arguments: [CanonicalSessionOrganizationInput(
                explicitOrganizationId: explicitOrganizationId,
                rememberedOrganizationId: rememberedOrganizationId,
                documentOrganizationId: documentOrganizationId,
                probes: probes
            )]
        )
    }

    /// Switcher ids. Nil when the script did not answer.
    static func sessionMembershipIds(
        discoveredIds: [String],
        previousIds: [String],
        rememberedOrganizationId: String?,
        documentOrganizationId: String?,
        explicitOrganizationId: String?,
        discoveryIncomplete: Bool
    ) -> [String]? {
        decode(
            [String].self,
            function: "sessionMembershipIds",
            arguments: [CanonicalSessionMembershipInput(
                discoveredIds: discoveredIds,
                previousIds: previousIds,
                rememberedOrganizationId: rememberedOrganizationId,
                documentOrganizationId: documentOrganizationId,
                explicitOrganizationId: explicitOrganizationId,
                discoveryIncomplete: discoveryIncomplete
            )]
        )
    }

    // MARK: - Material order delivery

    /// Orders carry a required day and time. Quotes never do. Nil when the script did not answer.
    static func materialOrderIncludesDeliveryRequired(_ requestType: String?) -> Bool? {
        decode(Bool.self, function: "materialOrderIncludesDeliveryRequired", arguments: [requestType])
    }

    /// Tomorrow in `timeZone`, or the next Monday when `now` is Saturday or Sunday. Nil when the script did not answer.
    static func defaultMaterialDeliveryDayKey(now: Date, timeZone: String = OrganizationRulebookContext.timeZoneIdentifier) -> String? {
        let key = decode(
            String.self,
            function: "defaultMaterialDeliveryDayKey",
            arguments: [isoString(from: now), timeZone]
        )
        guard let key, key.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else {
            return nil
        }
        return key
    }

    /// The required-delivery instant for a day and clock the user chose. Nil when the script did not answer.
    static func materialDeliveryInstant(dayKey: String, clockMinutes: Int, timeZone: String = OrganizationRulebookContext.timeZoneIdentifier) -> Date? {
        guard let dayJSON = jsonFragment(dayKey), let zoneJSON = jsonFragment(timeZone) else { return nil }
        return scriptDate(from: "ProjectPlannerCanonical.materialDeliveryInstant(\(dayJSON), \(clockMinutes), \(zoneJSON))")
    }

    /// Default required delivery for an order opened at `now`. Nil when the script did not answer — do not invent 08:00.
    static func defaultMaterialDeliveryRequiredAt(now: Date, timeZone: String = OrganizationRulebookContext.timeZoneIdentifier) -> Date? {
        let reference = isoString(from: now)
        guard let referenceJSON = jsonFragment(reference), let zoneJSON = jsonFragment(timeZone) else { return nil }
        return scriptDate(
            from: "ProjectPlannerCanonical.defaultMaterialDeliveryRequiredAt(\(referenceJSON), \(zoneJSON))"
        )
    }

    /// London day key of an instant. Used when the user edits the delivery day.
    static func dayKeyInOrganizationZone(_ date: Date, timeZone: String = OrganizationRulebookContext.timeZoneIdentifier) -> String? {
        let key = decode(
            String.self,
            function: "dayKeyInOrganizationZone",
            arguments: [isoString(from: date), timeZone]
        )
        guard let key, key.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil else {
            return nil
        }
        return key
    }

    /// Clock minutes of an instant in `timeZone`. Used when the user edits the delivery time.
    static func clockMinutesFromDeliveryInstant(_ at: Date, timeZone: String = OrganizationRulebookContext.timeZoneIdentifier) -> Int? {
        let reference = isoString(from: at)
        guard let referenceJSON = jsonFragment(reference), let zoneJSON = jsonFragment(timeZone) else { return nil }
        let expression = """
        (() => {
          const at = new Date(\(referenceJSON));
          if (Number.isNaN(at.getTime())) return null;
          return ProjectPlannerCanonical.clockMinutesFromDeliveryInstant(at, \(zoneJSON));
        })()
        """
        return decodeExpression(Int.self, expression)
    }

    /// "Monday 12 October at 08:00". Nil when the script did not answer.
    static func formatMaterialDeliveryRequired(_ at: Date, timeZone: String = OrganizationRulebookContext.timeZoneIdentifier) -> String? {
        let reference = isoString(from: at)
        guard let referenceJSON = jsonFragment(reference), let zoneJSON = jsonFragment(timeZone) else { return nil }
        let expression = """
        (() => {
          const at = new Date(\(referenceJSON));
          if (Number.isNaN(at.getTime())) return null;
          return ProjectPlannerCanonical.formatMaterialDeliveryRequired(at, \(zoneJSON));
        })()
        """
        guard let label = decodeExpression(String.self, expression)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !label.isEmpty else {
            return nil
        }
        return label
    }

    /// The email and history line for an order. Quotes, and a missing instant, do not call the formatter.
    static func orderDeliveryRequiredLabel(requestType: String?, at: Date?, timeZone: String = OrganizationRulebookContext.timeZoneIdentifier) -> String? {
        guard materialOrderIncludesDeliveryRequired(requestType) == true, let at else { return nil }
        return formatMaterialDeliveryRequired(at, timeZone: timeZone)
    }

    /// `FULL_DAY`, `AM`, or `PM` for a leave record's slot.
    static func leaveSlotKind(_ timeSlot: String?) -> String {
        decode(String.self, function: "leaveSlotKind", arguments: [timeSlot]) ?? "FULL_DAY"
    }

    // MARK: - Clashes

    /// Index groups of two or more overlapping intervals (`overlappingIntervalGroups`), in the script's order.
    static func overlappingIntervalGroups(_ intervals: [CanonicalMinuteInterval?]) -> [[Int]]? {
        decode([[Int]].self, function: "overlappingIntervalGroups", arguments: [intervals])
    }

    // MARK: - Paid hours

    /// Paid hours for one booking on its London day. Daily Overview, the weekly report, timesheets and
    /// invoicing all read this; web runs the same function. Memoised per distinct input.
    static func payrollHoursResult(_ input: CanonicalPayrollHoursInput) -> CanonicalPayrollHours? {
        payrollHoursMemo.value(for: input) {
            decode(CanonicalPayrollHours.self, function: "payrollHoursResult", arguments: [input])
        }
    }

    /// Weekly-report day units: weighted paid hours over the standard paid day, capped at 1.5.
    /// RULEBOOK 1.49.0 §7/§8: with `standardHours` and `standardPartDayHours` (`payrollHoursResult`) a set-window weekend
    /// day's standard part counts in days of that day's counts-as (the script splits only when the divisor differs).
    static func reportDayValue(
        totalPaidHours: Double,
        standardPaidHours: Double,
        standardHours: Double? = nil,
        standardPartDayHours: Double? = nil
    ) -> Double? {
        var payload: [String: Any] = ["totalPaidHours": totalPaidHours, "standardPaidHours": standardPaidHours]
        if let standardHours { payload["standardHours"] = standardHours }
        if let standardPartDayHours { payload["standardPartDayHours"] = standardPartDayHours }
        guard let json = jsonObjectFragment(payload) else { return nil }
        return decodeExpression(Double.self, "ProjectPlannerCanonical.reportDayValue(\(json))")
    }

    /// Subcontractor day units: a full day is 1, anything else 0.5.
    static func subcontractorDayValue(_ timeSlot: String) -> Double? {
        decode(Double.self, function: "subcontractorDayValue", arguments: [timeSlot])
    }

    // MARK: - Open bookings

    /// Still on the job: Confirmed or Tentative (`isOpenBookingStatus`). Completed and Cancelled are not.
    /// Nil only when the script did not run.
    static func isOpenBookingStatus(_ status: String) -> Bool? {
        decode(Bool.self, function: "isOpenBookingStatus", arguments: [status])
    }

    // MARK: - Weekly report pay

    /// One pay line: a PAYE line shows `PAYE`, no figure, and is not totalled. Nil when the script did not run.
    static func reportPayCell(_ line: CanonicalReportPayLine) -> CanonicalReportPayCell? {
        decode(CanonicalReportPayCell.self, function: "reportPayCell", arguments: [line])
    }

    /// Pay total of the lines that count; PAYE lines add nothing. Nil when the script did not run.
    static func reportPayTotal(_ lines: [CanonicalReportPayLine]) -> Double? {
        decode(Double.self, function: "reportPayTotal", arguments: [lines])
    }

    /// A person's total row: `PAYE` when every line is PAYE, otherwise the total of the counted lines.
    static func reportPersonPayCell(_ lines: [CanonicalReportPayLine]) -> CanonicalReportPayCell? {
        decode(CanonicalReportPayCell.self, function: "reportPersonPayCell", arguments: [lines])
    }

    // MARK: - Dismissed warnings

    /// Key a dismissed qualification warning is stored under. Both apps store and read the same key.
    static func qualificationDismissKey(operativeId: String, qualificationId: String, expiryDayKey: String) -> String? {
        decode(String.self, function: "qualificationDismissKey", arguments: [operativeId, qualificationId, expiryDayKey])
    }

    /// Qualification rows minus the expired ones whose `dismissKey` is in `dismissedKeys`.
    static func withoutDismissedQualificationRows(
        _ rows: [[String: Any]],
        dismissedKeys: [String]
    ) -> [[String: Any]]? {
        guard let rowsJSON = jsonObjectFragment(rows), let keysJSON = jsonFragment(dismissedKeys) else { return nil }
        return objectRows(call: "withoutDismissedQualificationRows(\(rowsJSON), \(keysJSON))")
    }

    // MARK: - User profile

    struct CanonicalStaffAccountRole: Codable, Hashable, Sendable {
        var isSuperAdmin: Bool
        var isAdmin: Bool
        var isManager: Bool
        var isOperativeMode: Bool
    }

    struct CanonicalEmploymentChange: Equatable, Sendable {
        var employmentType: String
        var employmentTypeTransitionFrom: String?
        var employmentTypeEffectiveAt: Date?
    }

    /// `paye` or `self_employed`. `selfEmployed` is accepted on read only.
    static func normalizeEmploymentType(_ raw: String?) -> String? {
        decode(String.self, function: "normalizeEmploymentType", arguments: [raw])
    }

    static func employmentTypeOnDay(
        employmentType: String?,
        transitionFrom: String?,
        effectiveAt: Date?,
        date: Date,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> String? {
        let user = CanonicalEmploymentUser(
            employmentType: employmentType,
            employmentTypeTransitionFrom: transitionFrom,
            employmentTypeEffectiveAt: effectiveAt.map { isoString(from: $0) }
        )
        return decode(String.self, function: "employmentTypeOnDay", arguments: [user, isoString(from: date), timeZone])
    }

    static func isBillableSelfEmployedDay(
        employmentType: String?,
        transitionFrom: String?,
        effectiveAt: Date?,
        date: Date,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> Bool {
        let user = CanonicalEmploymentUser(
            employmentType: employmentType,
            employmentTypeTransitionFrom: transitionFrom,
            employmentTypeEffectiveAt: effectiveAt.map { isoString(from: $0) }
        )
        return decode(Bool.self, function: "isBillableSelfEmployedDay", arguments: [user, isoString(from: date), timeZone]) ?? false
    }

    /// `effectiveAt == nil` is the script's immediate change: the new type is stored and the transition is cleared.
    static func applyEmploymentTypeChange(
        previousType: String?,
        nextType: String,
        previousTransitionFrom: String?,
        previousEffectiveAt: Date?,
        effectiveAt: Date?,
        now: Date = Date(),
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> CanonicalEmploymentChange? {
        let payload = CanonicalEmploymentChangeInput(
            previousType: previousType,
            nextType: nextType,
            previousTransitionFrom: previousTransitionFrom,
            previousEffectiveAt: previousEffectiveAt.map { isoString(from: $0) },
            effectiveAt: effectiveAt.map { isoString(from: $0) } ?? "immediate",
            now: isoString(from: now),
            timeZone: timeZone
        )
        guard let payloadJSON = jsonFragment(payload) else { return nil }
        let expression = """
        (() => {
          const input = \(payloadJSON);
          const asDate = (value) => (typeof value === "string" && value !== "immediate" ? new Date(value) : value);
          input.now = asDate(input.now);
          input.previousEffectiveAt = asDate(input.previousEffectiveAt);
          input.effectiveAt = asDate(input.effectiveAt);
          return ProjectPlannerCanonical.applyEmploymentTypeChange(input);
        })()
        """
        guard let decoded = decodeExpression(CanonicalEmploymentChangeWire.self, expression) else {
            return nil
        }
        return CanonicalEmploymentChange(
            employmentType: decoded.employmentType,
            employmentTypeTransitionFrom: decoded.employmentTypeTransitionFrom,
            employmentTypeEffectiveAt: parseScriptDate(decoded.employmentTypeEffectiveAt)
        )
    }

    static func employmentEffectiveLabel(
        employmentType: String?,
        transitionFrom: String?,
        effectiveAt: Date?,
        now: Date = Date(),
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> String? {
        let user = CanonicalEmploymentUser(
            employmentType: employmentType,
            employmentTypeTransitionFrom: transitionFrom,
            employmentTypeEffectiveAt: effectiveAt.map { isoString(from: $0) }
        )
        guard let userJSON = jsonFragment(user), let nowJSON = jsonFragment(isoString(from: now)), let zoneJSON = jsonFragment(timeZone) else {
            return nil
        }
        let expression = """
        (() => {
          const user = \(userJSON);
          if (typeof user.employmentTypeEffectiveAt === "string") user.employmentTypeEffectiveAt = new Date(user.employmentTypeEffectiveAt);
          return ProjectPlannerCanonical.employmentEffectiveLabel(user, new Date(\(nowJSON)), \(zoneJSON));
        })()
        """
        return decodeExpression(String.self, expression)
    }

    /// `operative`, `manager`, or `admin`.
    static func accountKindFromFlags(
        isSuperAdmin: Bool,
        role: String?,
        adminAccess: Bool,
        manager: Bool,
        operativeMode: Bool
    ) -> String? {
        let flags = CanonicalAccountFlags(
            isSuperAdmin: isSuperAdmin,
            role: role,
            adminAccess: adminAccess,
            manager: manager,
            operativeMode: operativeMode
        )
        return decode(String.self, function: "accountKindFromFlags", arguments: [flags])
    }

    // MARK: - People lists

    /// Fields `rosterSegment` and `listedRosterUsers` read. `id` is only so the filtered rows map back onto `AppUser`.
    struct CanonicalRosterProfile: Codable, Equatable, Sendable {
        var id: String
        var email: String
        var firstName: String
        var surname: String
        var name: String
        var displayName: String
        var passwordSet: Bool
        var isActive: Bool
        var mobileNumber: String?

        init(user: AppUser) {
            id = user.id
            email = user.email
            firstName = user.firstName
            surname = user.surname
            name = user.documentName
            displayName = user.documentDisplayName
            passwordSet = user.passwordSet
            isActive = user.isActive
            mobileNumber = user.mobileNumber
        }
    }

    /// `"active"`, `"inactive"`, or `"pending"`. Nil when the script did not run.
    static func rosterSegment(_ profile: CanonicalRosterProfile) -> String? {
        decode(String.self, function: "rosterSegment", arguments: [profile])
    }

    static func rosterSegment(_ user: AppUser) -> String? {
        rosterSegment(CanonicalRosterProfile(user: user))
    }

    /// Anonymised deleted profile. Nil when the script did not run.
    static func isAnonymisedDeletedProfile(_ profile: CanonicalRosterProfile) -> Bool? {
        decode(Bool.self, function: "isAnonymisedDeletedProfile", arguments: [profile])
    }

    static func isAnonymisedDeletedProfile(_ user: AppUser) -> Bool? {
        isAnonymisedDeletedProfile(CanonicalRosterProfile(user: user))
    }

    /// Rows the people lists may show. `claimedEmails` nil means the `userEmails` read failed, so a pending invite with an email stays.
    static func listedRosterUsers(_ users: [CanonicalRosterProfile], claimedEmails: [String]?) -> [CanonicalRosterProfile]? {
        guard let usersJSON = jsonFragment(users), let claimedJSON = claimedEmailsJSON(claimedEmails) else { return nil }
        return decodeExpression(
            [CanonicalRosterProfile].self,
            "ProjectPlannerCanonical.listedRosterUsers(\(usersJSON), \(claimedJSON))"
        )
    }

    /// Same list as `listedRosterUsers` on the profiles, returned as the original accounts in that order.
    /// Nil when the script did not run. Does not classify anyone locally.
    static func listedRosterUsers(_ users: [AppUser], claimedEmails: Set<String>?) -> [AppUser]? {
        let profiles = users.map { CanonicalRosterProfile(user: $0) }
        guard let listed = listedRosterUsers(profiles, claimedEmails: claimedEmails.map(Array.init)) else {
            return nil
        }
        var byId: [String: AppUser] = [:]
        for user in users where !byId.keys.contains(user.id) {
            byId[user.id] = user
        }
        return listed.compactMap { byId[$0.id] }
    }

    /// Fields `listedCurrentLabourPeople` reads. `id` maps the filtered rows back onto the Swift model.
    struct CanonicalCurrentLabourPerson: Codable, Equatable, Sendable {
        var id: String
        var email: String
        var firstName: String
        var surname: String
        var name: String
        var displayName: String

        init(user: AppUser) {
            id = user.id
            email = user.email
            firstName = user.firstName
            surname = user.surname
            name = user.documentName
            displayName = user.documentDisplayName
        }

        init(operative: Operative) {
            id = operative.id.uuidString
            email = operative.email
            firstName = operative.firstName
            surname = operative.lastName
            // Same string as `Operative.name`. That computed property is main-actor isolated.
            name = "\(operative.firstName) \(operative.lastName)".trimmingCharacters(in: .whitespaces)
            displayName = ""
        }
    }

    /// People who can still be warned, shown as unbooked, or offered in a scheduling picker.
    /// An anonymised deleted profile is omitted. Nil when the script did not run.
    static func listedCurrentLabourPeople(_ people: [CanonicalCurrentLabourPerson]) -> [CanonicalCurrentLabourPerson]? {
        decode([CanonicalCurrentLabourPerson].self, function: "listedCurrentLabourPeople", arguments: [people])
    }

    /// Same list as `listedCurrentLabourPeople` on the profiles, in that order.
    static func listedCurrentLabourPeople(_ users: [AppUser]) -> [AppUser]? {
        let people = users.map { CanonicalCurrentLabourPerson(user: $0) }
        guard let listed = listedCurrentLabourPeople(people) else { return nil }
        var byId: [String: AppUser] = [:]
        for user in users where !byId.keys.contains(user.id) {
            byId[user.id] = user
        }
        return listed.compactMap { byId[$0.id] }
    }

    /// Same list for roster operatives. The script reads email and name; it does not read `isActive`.
    static func listedCurrentLabourPeople(_ operatives: [Operative]) -> [Operative]? {
        let people = operatives.map { CanonicalCurrentLabourPerson(operative: $0) }
        guard let listed = listedCurrentLabourPeople(people) else { return nil }
        var byId: [String: Operative] = [:]
        for operative in operatives where byId[operative.id.uuidString] == nil {
            byId[operative.id.uuidString] = operative
        }
        return listed.compactMap { byId[$0.id] }
    }

    /// One `users` row `resolveInviteEmailClaim` reads. A missing `passwordSet` stays nil so the script does not treat it as a finished account.
    struct CanonicalInviteEmailClaimUser: Codable, Equatable, Sendable {
        var userId: String?
        var email: String
        var firstName: String
        var surname: String
        var lastName: String?
        var name: String
        var displayName: String
        var passwordSet: Bool?
        var isActive: Bool?
        var mobileNumber: String?
    }

    /// `organizations/{orgId}/userEmails/{email}`. Nil `emailPointer` on the input means that read failed.
    struct CanonicalInviteEmailPointer: Codable, Equatable, Sendable {
        var exists: Bool
        var pointedUserId: String?
        var pointedUser: CanonicalInviteEmailClaimUser?
    }

    struct CanonicalInviteEmailClaimInput: Codable, Equatable, Sendable {
        var inviteEmail: String
        var existingUsers: [CanonicalInviteEmailClaimUser]
        var emailPointer: CanonicalInviteEmailPointer?
    }

    /// `action` is `allow` or `block`. `reuseUserId` is a leftover placeholder, never an anonymised tombstone.
    struct CanonicalInviteEmailClaimDecision: Codable, Equatable, Sendable {
        var action: String
        var reuseUserId: String?
    }

    /// Nil when the script did not run. Do not invent a block or an allow.
    static func resolveInviteEmailClaim(_ input: CanonicalInviteEmailClaimInput) -> CanonicalInviteEmailClaimDecision? {
        decode(CanonicalInviteEmailClaimDecision.self, function: "resolveInviteEmailClaim", arguments: [input])
    }

    /// True only when `resolveInviteEmailClaim` returns `block`. Nil when the script did not run.
    static func inviteEmailHasLiveClaim(_ input: CanonicalInviteEmailClaimInput) -> Bool? {
        decode(Bool.self, function: "inviteEmailHasLiveClaim", arguments: [input])
    }

    /// The only `users` query Add User may run: this organisation and this email.
    struct CanonicalInviteEmailOrgLookup: Codable, Equatable, Sendable {
        var organizationId: String
        var email: String
    }

    /// Nil when the script did not run. An empty organisation id or email is not a query.
    static func inviteEmailOrgLookupConstraints(organizationId: String, email: String) -> CanonicalInviteEmailOrgLookup? {
        decode(
            CanonicalInviteEmailOrgLookup.self,
            function: "inviteEmailOrgLookupConstraints",
            arguments: [organizationId, email]
        )
    }

    /// Pending invite flags. Age confirmation is not in this map.
    struct CanonicalInvitePlaceholderWriteFields: Codable, Equatable, Sendable {
        var passwordSet: Bool
        var isActive: Bool
        var isSuperAdmin: Bool
        var policyAccepted: Bool
    }

    /// Nil when the script did not run. Do not invent `passwordSet: false` locally.
    static func invitePlaceholderUserWriteFields() -> CanonicalInvitePlaceholderWriteFields? {
        decode(CanonicalInvitePlaceholderWriteFields.self, function: "invitePlaceholderUserWriteFields", arguments: [])
    }

    /// False means Add User does not create `organizations/{orgId}/operativeProfiles/{newUserId}`.
    /// Rates stay on `users/{uid}`. Nil when the script did not run. Do not treat a missing result as false.
    static func inviteWritesOperativeProfile() -> Bool? {
        decode(Bool.self, function: "inviteWritesOperativeProfile", arguments: [])
    }

    /// True only when the creator uid is the document being created. Nil when the script did not run.
    static func userCreateRequiresAgeConfirmation(creatorUserId: String, targetUserId: String) -> Bool? {
        decode(
            Bool.self,
            function: "userCreateRequiresAgeConfirmation",
            arguments: [CanonicalAgeConfirmationInput(creatorUserId: creatorUserId, targetUserId: targetUserId)]
        )
    }

    struct CanonicalAgeConfirmationInput: Codable, Equatable, Sendable {
        var creatorUserId: String
        var targetUserId: String
    }

    /// Self-create age keys. They are not written on an admin invite placeholder.
    static var userSelfCreateAgeFields: [String]? {
        constant("USER_SELF_CREATE_AGE_FIELDS", as: [String].self)
    }

    private static func claimedEmailsJSON(_ claimedEmails: [String]?) -> String? {
        guard let claimedEmails else { return "null" }
        return jsonFragment(claimedEmails)
    }

    // MARK: - Notification preferences and inbox destinations

    struct CanonicalNotificationDestination: Codable, Equatable, Sendable {
        var kind: String
        var relatedId: String?
        var dayKey: String?
        var userId: String?
    }

    struct CanonicalTimesheetSubmissionNotice: Codable, Equatable, Sendable {
        var runIndex: Int
        var occurrenceKey: String
        var paymentDayKey: String
        var deadlineDayKey: String
        var notifyDayKey: String
        var notifyHour: Int
        var notifyMinute: Int
        var deadlineHour: Int
        var deadlineMinute: Int
        var title: String
        var message: String
    }

    struct CanonicalTimesheetSubmissionEntry: Codable, Hashable, Sendable {
        var timesheetDeadlineDay: Int
        var timesheetDeadlineWeekday: String
        var timesheetDeadlineHour: Int
        var timesheetDeadlineMinute: Int
        var notifyDay: Int
        var notifyWeekday: String
        var notifyHour: Int
        var notifyMinute: Int
        var notifyCustomised: Bool

        init(
            timesheetDeadlineDay: Int = 0,
            timesheetDeadlineWeekday: String = "",
            timesheetDeadlineHour: Int = 17,
            timesheetDeadlineMinute: Int = 0,
            notifyDay: Int = 0,
            notifyWeekday: String = "",
            notifyHour: Int = 8,
            notifyMinute: Int = 0,
            notifyCustomised: Bool = false
        ) {
            self.timesheetDeadlineDay = timesheetDeadlineDay
            self.timesheetDeadlineWeekday = timesheetDeadlineWeekday
            self.timesheetDeadlineHour = timesheetDeadlineHour
            self.timesheetDeadlineMinute = timesheetDeadlineMinute
            self.notifyDay = notifyDay
            self.notifyWeekday = notifyWeekday
            self.notifyHour = notifyHour
            self.notifyMinute = notifyMinute
            self.notifyCustomised = notifyCustomised
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            timesheetDeadlineDay = try container.decodeIfPresent(Int.self, forKey: .timesheetDeadlineDay) ?? 0
            timesheetDeadlineWeekday = try container.decodeIfPresent(String.self, forKey: .timesheetDeadlineWeekday) ?? ""
            timesheetDeadlineHour = try container.decodeIfPresent(Int.self, forKey: .timesheetDeadlineHour) ?? 17
            timesheetDeadlineMinute = try container.decodeIfPresent(Int.self, forKey: .timesheetDeadlineMinute) ?? 0
            notifyDay = try container.decodeIfPresent(Int.self, forKey: .notifyDay) ?? 0
            notifyWeekday = try container.decodeIfPresent(String.self, forKey: .notifyWeekday) ?? ""
            notifyHour = try container.decodeIfPresent(Int.self, forKey: .notifyHour) ?? 8
            notifyMinute = try container.decodeIfPresent(Int.self, forKey: .notifyMinute) ?? 0
            notifyCustomised = try container.decodeIfPresent(Bool.self, forKey: .notifyCustomised) ?? false
        }
    }

    /// Toggle keys in script order. Nil when the script did not answer — do not invent a list.
    static var notificationPreferenceKeys: [String]? {
        constant("NOTIFICATION_PREFERENCE_KEYS", as: [String].self)
    }

    /// Defaults from the script. Nil when the script did not answer — do not invent a map.
    static var defaultUserNotificationPreferences: [String: Bool]? {
        constant("DEFAULT_USER_NOTIFICATION_PREFERENCES", as: [String: Bool].self)
    }

    /// `users/{uid}` fields a profile save must not drop. Nil when the script did not answer.
    static var userDocumentFields: [String]? {
        constant("USER_DOCUMENT_FIELDS", as: [String].self)
    }

    static var timesheetSubmissionNoticeType: String? {
        constant("TIMESHEET_SUBMISSION_NOTICE_TYPE", as: String.self)
    }

    static var timesheetSubmissionNoticeTitle: String? {
        constant("TIMESHEET_SUBMISSION_NOTICE_TITLE", as: String.self)
    }

    /// Close of play. Nil when the script did not answer — do not invent 17:00.
    static var timesheetCloseOfPlayHour: Int? {
        constant("TIMESHEET_CLOSE_OF_PLAY_HOUR", as: Int.self)
    }

    static var timesheetCloseOfPlayMinute: Int? {
        constant("TIMESHEET_CLOSE_OF_PLAY_MINUTE", as: Int.self)
    }

    /// Notify-at clock. Nil when the script did not answer — do not invent 08:00.
    static var timesheetNotifyHour: Int? {
        constant("TIMESHEET_NOTIFY_HOUR", as: Int.self)
    }

    static var timesheetNotifyMinute: Int? {
        constant("TIMESHEET_NOTIFY_MINUTE", as: Int.self)
    }

    /// Missing keys are on. `bookingConflicts` fills `bookingClashes` only when the new key is absent.
    /// Nil when the script did not answer.
    static func parseUserNotificationPreferences(_ raw: [String: Any]?) -> [String: Bool]? {
        let json = raw.flatMap(jsonObjectFragment) ?? "null"
        return decodeExpression(
            [String: Bool].self,
            "ProjectPlannerCanonical.parseUserNotificationPreferences(\(json))"
        )
    }

    /// Dotted `notificationPreferences.{key}` updates. Never a replacement of the map.
    /// Nil when the script did not answer.
    static func userNotificationPreferenceFieldPatch(_ prefs: [String: Bool]) -> [String: Bool]? {
        guard let json = jsonObjectFragment(prefs) else { return nil }
        return decodeExpression(
            [String: Bool].self,
            "ProjectPlannerCanonical.userNotificationPreferenceFieldPatch(\(json))"
        )
    }

    /// Nested bools for the known toggle keys. Does not include legacy keys or the cut-off clock.
    /// Nil when the script did not answer.
    static func userNotificationPreferencesToFirestore(_ prefs: [String: Bool]) -> [String: Bool]? {
        guard let json = jsonObjectFragment(prefs) else { return nil }
        return decodeExpression(
            [String: Bool].self,
            "ProjectPlannerCanonical.userNotificationPreferencesToFirestore(\(json))"
        )
    }

    /// The toggle that gates `type`, or nil when this type has no toggle or the script did not answer.
    static func notificationPreferenceKeyForType(_ type: String) -> String? {
        guard let json = jsonFragment(type) else { return nil }
        return decodeExpression(
            String.self,
            "ProjectPlannerCanonical.notificationPreferenceKeyForType(\(json))"
        )
    }

    /// Types with no toggle stay allowed. Nil when the script did not answer — do not invent a block.
    static func notificationPreferenceAllowsDelivery(prefs: [String: Bool], type: String) -> Bool? {
        guard let prefsJSON = jsonObjectFragment(prefs), let typeJSON = jsonFragment(type) else { return nil }
        return decodeExpression(
            Bool.self,
            "ProjectPlannerCanonical.notificationPreferenceAllowsDelivery(\(prefsJSON), \(typeJSON))"
        )
    }

    /// `catalogue.projects` / `catalogue.smallWorks` for My notifications. The script applies super-admin and operative rules.
    struct CanonicalWorkCatalogueToggles: Codable, Equatable, Sendable {
        var projects: Bool
        var smallWorks: Bool
    }

    /// Role plus catalogue toggles, and the optional people / clients / materials flags.
    /// A nil flag is omitted from the script call, which treats that flag as visible for staff.
    struct CanonicalNotificationPreferenceAudience: Codable, Equatable, Sendable {
        var role: CanonicalStaffAccountRole
        var catalogue: CanonicalWorkCatalogueToggles
        var canManagePeople: Bool? = nil
        var canManageClients: Bool? = nil
        var canManageMaterials: Bool? = nil
    }

    struct CanonicalNotificationPreferenceCopy: Codable, Equatable, Sendable {
        var label: String
        var description: String
    }

    /// Keys this account may see, in script order. Nil when the script did not answer — do not invent a list.
    static func visibleNotificationPreferenceKeys(
        _ audience: CanonicalNotificationPreferenceAudience
    ) -> [String]? {
        decode([String].self, function: "visibleNotificationPreferenceKeys", arguments: [audience])
    }

    /// Whether one key is on that list. Nil when the script did not answer.
    static func notificationPreferenceIsVisible(
        _ key: String,
        audience: CanonicalNotificationPreferenceAudience
    ) -> Bool? {
        decode(Bool.self, function: "notificationPreferenceIsVisible", arguments: [key, audience])
    }

    /// Label and description for a toggle. Nil when the script did not answer — do not invent copy.
    static func notificationPreferenceCopy(
        _ key: String,
        audience: CanonicalNotificationPreferenceAudience? = nil
    ) -> CanonicalNotificationPreferenceCopy? {
        let audienceArgument: Encodable? = audience
        return decode(
            CanonicalNotificationPreferenceCopy.self,
            function: "notificationPreferenceCopy",
            arguments: [key, audienceArgument]
        )
    }

    struct CanonicalUnreadNotificationRow: Codable, Equatable, Sendable {
        var userId: String?
        var isRead: Bool
    }

    /// One inbox row for visibility, order, and the unread count. `createdAt` is unix milliseconds.
    struct CanonicalInboxNotificationRow: Codable, Equatable, Sendable {
        var id: String
        var userId: String?
        var isRead: Bool
        var createdAt: Double
    }

    /// Rows `inboxNotificationVisibleToUser` keeps, newest first via `compareInboxNotificationsByCreatedAt`.
    /// Nil when the script did not answer — do not filter or sort in Swift.
    static func visibleSortedInboxNotifications(
        _ rows: [CanonicalInboxNotificationRow],
        userId: String
    ) -> [CanonicalInboxNotificationRow]? {
        guard let rowsJSON = jsonFragment(rows), let userJSON = jsonFragment(userId) else { return nil }
        return decodeExpression(
            [CanonicalInboxNotificationRow].self,
            "(\(rowsJSON)).filter(function(row){return ProjectPlannerCanonical.inboxNotificationVisibleToUser(row,\(userJSON));}).sort(ProjectPlannerCanonical.compareInboxNotificationsByCreatedAt)"
        )
    }

    /// Inbox types that send one FCM alert. Nil when the script did not answer.
    static func devicePushNotificationTypes() -> [String]? {
        decodeExpression([String].self, "ProjectPlannerCanonical.devicePushNotificationTypes()")
    }

    /// The only device-push allow-list. Nil when the script did not answer.
    static func notificationDeliversDevicePush(_ type: String) -> Bool? {
        guard let json = jsonFragment(type) else { return nil }
        return decodeExpression(Bool.self, "ProjectPlannerCanonical.notificationDeliversDevicePush(\(json))")
    }

    /// Unread rows for this user on the list the centre already shows. Nil when the script did not answer.
    static func unreadNotificationBadgeCount(
        notifications: [CanonicalUnreadNotificationRow],
        userId: String
    ) -> Int? {
        decode(Int.self, function: "unreadNotificationBadgeCount", arguments: [notifications, userId])
    }

    /// When true, opening the app clears the home-screen icon badge and leaves the in-app number alone.
    static var notificationIconBadgeClearsOnForeground: Bool? {
        constant("NOTIFICATION_ICON_BADGE_CLEARS_ON_FOREGROUND", as: Bool.self)
    }

    /// Nil when the script did not answer — do not invent a destination.
    static func notificationDestination(
        type: String,
        relatedId: String?,
        dayKey: String?,
        catalogue: String?,
        role: String,
        deepLinkUserId: String?
    ) -> CanonicalNotificationDestination? {
        let input = CanonicalNotificationDestinationInput(
            type: type,
            relatedId: relatedId,
            dayKey: dayKey,
            catalogue: catalogue,
            role: role,
            deepLinkUserId: deepLinkUserId
        )
        return decode(
            CanonicalNotificationDestination.self,
            function: "notificationDestination",
            arguments: [input]
        )
    }

    /// Notices whose notify-at has arrived at `reference`. Nil when the script did not answer.
    static func dueTimesheetSubmissionNotices(
        reference: Date,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier,
        invoicing: OrganizationInvoicingSettings
    ) -> [CanonicalTimesheetSubmissionNotice]? {
        let referenceIso = isoString(from: reference)
        var payload: [String: Any] = [
            "referenceIso": referenceIso,
            "timeZone": timeZone,
            "paymentRunMode": invoicing.paymentRunMode.rawValue,
            "paymentDateMode": invoicing.paymentDateMode.rawValue,
            "paymentRunDateRanges": invoicing.paymentRunDateRanges.map {
                ["startDay": $0.startDay, "endDay": $0.endDay]
            },
            "paymentDates": invoicing.paymentDates,
            "recurringRunStartDay": invoicing.recurringRunStartDay.rawValue,
            "recurringRunEndDay": invoicing.recurringRunEndDay.rawValue,
            "recurringPaymentDay": invoicing.recurringPaymentDay.rawValue,
        ]
        if let entries = invoicing.timesheetSubmission, !entries.isEmpty {
            payload["timesheetSubmission"] = entries.map { entry in
                [
                    "timesheetDeadlineDay": entry.timesheetDeadlineDay,
                    "timesheetDeadlineWeekday": entry.timesheetDeadlineWeekday,
                    "timesheetDeadlineHour": entry.timesheetDeadlineHour,
                    "timesheetDeadlineMinute": entry.timesheetDeadlineMinute,
                    "notifyDay": entry.notifyDay,
                    "notifyWeekday": entry.notifyWeekday,
                    "notifyHour": entry.notifyHour,
                    "notifyMinute": entry.notifyMinute,
                    "notifyCustomised": entry.notifyCustomised,
                ]
            }
        }
        guard let json = jsonObjectFragment(payload) else { return nil }
        return decodeExpression(
            [CanonicalTimesheetSubmissionNotice].self,
            "ProjectPlannerCanonical.dueTimesheetSubmissionNotices(\(json))"
        )
    }

    static func timesheetSubmissionNoticeDedupKey(
        organizationId: String,
        paymentDayKey: String,
        runIndex: Int,
        userId: String
    ) -> String? {
        let input = CanonicalTimesheetSubmissionDedupInput(
            organizationId: organizationId,
            paymentDayKey: paymentDayKey,
            runIndex: runIndex,
            userId: userId
        )
        return decode(String.self, function: "timesheetSubmissionNoticeDedupKey", arguments: [input])
    }

    /// Deadline and notify-at for a calendar payment day. Nil when the script did not answer.
    static func defaultTimesheetSubmissionFromPaymentDay(_ paymentDay: Int) -> CanonicalTimesheetSubmissionEntry? {
        decode(
            CanonicalTimesheetSubmissionEntry.self,
            function: "defaultTimesheetSubmissionFromPaymentDay",
            arguments: [paymentDay]
        )
    }

    /// Deadline and notify-at for a recurring payday. Nil when the script did not answer.
    static func defaultTimesheetSubmissionFromPaymentWeekday(_ paymentWeekday: String) -> CanonicalTimesheetSubmissionEntry? {
        decode(
            CanonicalTimesheetSubmissionEntry.self,
            function: "defaultTimesheetSubmissionFromPaymentWeekday",
            arguments: [paymentWeekday]
        )
    }

    /// Keeps a customised row. Otherwise replaces it with the payment-day default. Nil when the script did not answer.
    static func timesheetSubmissionAfterPaymentDayChange(
        _ current: CanonicalTimesheetSubmissionEntry?,
        paymentDay: Int
    ) -> CanonicalTimesheetSubmissionEntry? {
        decode(
            CanonicalTimesheetSubmissionEntry.self,
            function: "timesheetSubmissionAfterPaymentDayChange",
            arguments: [current, paymentDay]
        )
    }

    /// Keeps a customised row. Otherwise replaces it with the weekday default. Nil when the script did not answer.
    static func timesheetSubmissionAfterPaymentWeekdayChange(
        _ current: CanonicalTimesheetSubmissionEntry?,
        paymentWeekday: String
    ) -> CanonicalTimesheetSubmissionEntry? {
        decode(
            CanonicalTimesheetSubmissionEntry.self,
            function: "timesheetSubmissionAfterPaymentWeekdayChange",
            arguments: [current, paymentWeekday]
        )
    }

    /// Inbox and preview sentence. Nil when the script did not answer — do not invent “17th” or “19th”.
    static func timesheetSubmissionNoticeCopy(_ input: CanonicalTimesheetNoticeCopyInput) -> String? {
        decode(String.self, function: "timesheetSubmissionNoticeCopy", arguments: [input])
    }

    static func parseTimesheetSubmissionList(
        _ input: CanonicalTimesheetSubmissionListInput
    ) -> [CanonicalTimesheetSubmissionEntry]? {
        decode(
            [CanonicalTimesheetSubmissionEntry].self,
            function: "parseTimesheetSubmissionList",
            arguments: [input]
        )
    }

    static func parseTimesheetSubmissionEntry(
        _ raw: CanonicalTimesheetSubmissionEntry?,
        fallback: CanonicalTimesheetSubmissionEntry
    ) -> CanonicalTimesheetSubmissionEntry? {
        decode(
            CanonicalTimesheetSubmissionEntry.self,
            function: "parseTimesheetSubmissionEntry",
            arguments: [raw, fallback]
        )
    }

    static func timesheetSubmissionToFirestore(_ entry: CanonicalTimesheetSubmissionEntry) -> [String: Any]? {
        guard let json = jsonFragment(entry) else { return nil }
        return objectDictionary("ProjectPlannerCanonical.timesheetSubmissionToFirestore(\(json))")
    }

    /// `timesheet_{userId}_{unixStartOfDay}` in the organisation zone. Nil when the script did not answer or the id is empty — do not build one from `Calendar.current`.
    static func timesheetDocumentId(userId: String, startDayKey: String, timeZone: String = OrganizationRulebookContext.timeZoneIdentifier) -> String? {
        guard let id = decode(String.self, function: "timesheetDocumentId", arguments: [userId, startDayKey, timeZone]),
              !id.isEmpty else {
            return nil
        }
        return id
    }

    /// Pay-run window that contains `referenceDayKey`. Nil when the script did not answer — do not invent a 1–15 window.
    static func timesheetPeriodFromInvoicing(
        paymentRunMode: String,
        ranges: [CanonicalPaymentRunRange],
        recurringRunStartDay: String,
        recurringRunEndDay: String,
        referenceDayKey: String,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> CanonicalTimesheetPeriod? {
        let input = CanonicalTimesheetPeriodInput(
            paymentRunMode: paymentRunMode,
            ranges: ranges,
            recurringRunStartDay: recurringRunStartDay,
            recurringRunEndDay: recurringRunEndDay,
            referenceDayKey: referenceDayKey,
            timeZone: timeZone
        )
        return decode(CanonicalTimesheetPeriod.self, function: "timesheetPeriodFromInvoicing", arguments: [input])
    }

    /// Stored start and end win. A start-only row is not stretched onto a wider live window.
    static func resolveTimesheetPeriod(
        storedStartDayKey: String,
        storedEndDayKey: String?,
        currentPeriod: CanonicalTimesheetPeriod
    ) -> CanonicalTimesheetPeriod? {
        let input = CanonicalResolveTimesheetPeriodInput(
            storedStartDayKey: storedStartDayKey,
            storedEndDayKey: storedEndDayKey,
            currentPeriod: currentPeriod
        )
        return decode(CanonicalTimesheetPeriod.self, function: "resolveTimesheetPeriod", arguments: [input])
    }

    /// True only when the stored row is that period. Nil when the script did not answer.
    static func timesheetPeriodMatches(
        storedStartDayKey: String,
        storedEndDayKey: String?,
        period: CanonicalTimesheetPeriod
    ) -> Bool? {
        struct Stored: Codable {
            var startDayKey: String
            var endDayKey: String?
        }
        return decode(
            Bool.self,
            function: "timesheetPeriodMatches",
            arguments: [Stored(startDayKey: storedStartDayKey, endDayKey: storedEndDayKey), period]
        )
    }

    /// Index of the row for this period, or -1. Nil when the script did not answer — do not pick a row by falling inside the live window.
    static func pickTimesheetRowForPeriod(
        rows: [CanonicalTimesheetPeriodCandidate],
        period: CanonicalTimesheetPeriod
    ) -> Int? {
        decode(Int.self, function: "pickTimesheetRowForPeriod", arguments: [rows, period])
    }

    struct CanonicalTimesheetPeriodCandidate: Codable, Equatable, Sendable {
        var startDayKey: String
        var endDayKey: String?
        var hasActivity: Bool?
    }

    /// `exported`, `signed`, `awaiting`, or `unsigned`. Nil when the script did not answer.
    static func timesheetListBucket(_ fields: CanonicalTimesheetStatusFields, hasLineManager: Bool) -> String? {
        decode(String.self, function: "timesheetListBucket", arguments: [fields, hasLineManager])
    }

    /// Signature and export instants. A Generate Invoice leftover on `exportedAt` is not an export. Nil when the script did not answer.
    static func parseTimesheetStatusFields(_ data: [String: Any]) -> CanonicalTimesheetStatusFields? {
        guard let json = jsonObjectFragment(data) else { return nil }
        return decodeExpression(
            CanonicalTimesheetStatusFields.self,
            "ProjectPlannerCanonical.parseTimesheetStatusFields(\(json))"
        )
    }

    static func isTimesheetFullySigned(_ fields: CanonicalTimesheetStatusFields, hasLineManager: Bool) -> Bool? {
        decode(Bool.self, function: "isTimesheetFullySigned", arguments: [fields, hasLineManager])
    }

    static func isTimesheetAwaitingSignOff(_ fields: CanonicalTimesheetStatusFields, hasLineManager: Bool) -> Bool? {
        decode(Bool.self, function: "isTimesheetAwaitingSignOff", arguments: [fields, hasLineManager])
    }

    static func isTimesheetExported(_ fields: CanonicalTimesheetStatusFields) -> Bool? {
        decode(Bool.self, function: "isTimesheetExported", arguments: [fields])
    }

    /// Operative or manager sign-off fields. Nil when the script did not answer — do not write a signature from the device clock alone.
    static func timesheetSignOffWriteFields(
        role: String,
        signedAtMs: Double,
        signedByName: String,
        signedByUserId: String? = nil,
        signatureImageBase64: String? = nil
    ) -> CanonicalTimesheetSignOffFields? {
        struct Input: Codable {
            var role: String
            var signedAtMs: Double
            var signedByName: String
            var signedByUserId: String?
            var signatureImageBase64: String?
        }
        return decode(
            CanonicalTimesheetSignOffFields.self,
            function: "timesheetSignOffWriteFields",
            arguments: [Input(
                role: role,
                signedAtMs: signedAtMs,
                signedByName: signedByName,
                signedByUserId: signedByUserId,
                signatureImageBase64: signatureImageBase64
            )]
        )
    }

    /// `{ exportedAtMs }`. Nil when the script did not answer. Generate Invoice does not call this.
    static func timesheetExportWriteFields(exportedAtMs: Double) -> CanonicalTimesheetExportFields? {
        decode(CanonicalTimesheetExportFields.self, function: "timesheetExportWriteFields", arguments: [exportedAtMs])
    }

    /// `userId`, `weekStartKey`, `weekEndKey`. Nil when the script did not answer.
    static func timesheetPeriodWriteFields(userId: String, startDayKey: String, endDayKey: String) -> CanonicalTimesheetPeriodWrite? {
        struct Input: Codable {
            var userId: String
            var startDayKey: String
            var endDayKey: String
        }
        return decode(
            CanonicalTimesheetPeriodWrite.self,
            function: "timesheetPeriodWriteFields",
            arguments: [Input(userId: userId, startDayKey: startDayKey, endDayKey: endDayKey)]
        )
    }

    /// Live window, snapshots taken when the window changed, and periods already stored on timesheet documents.
    static func selectableTimesheetPaymentRunPeriods(
        current: CanonicalTimesheetPaymentRunWindow,
        historicalWindows: [CanonicalPaymentRunHistoryWindow],
        observedPeriods: [CanonicalTimesheetPeriod],
        referenceDayKey: String,
        lookbackCount: Int = 120,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> [CanonicalSelectableTimesheetPeriod]? {
        struct Input: Codable {
            var current: CanonicalTimesheetPaymentRunWindow
            var historicalWindows: [CanonicalPaymentRunHistoryWindow]
            var observedPeriods: [CanonicalTimesheetPeriod]
            var referenceDayKey: String
            var lookbackCount: Int
            var timeZone: String
        }
        return decode(
            [CanonicalSelectableTimesheetPeriod].self,
            function: "selectableTimesheetPaymentRunPeriods",
            arguments: [Input(
                current: current,
                historicalWindows: historicalWindows,
                observedPeriods: observedPeriods,
                referenceDayKey: referenceDayKey,
                lookbackCount: lookbackCount,
                timeZone: timeZone
            )]
        )
    }

    /// Snapshot the previous window when the payment run changes. The same window returns the history unchanged. Nil when the script did not answer — do not write an empty history in its place.
    static func paymentRunHistoryAfterChange(
        previous: CanonicalTimesheetPaymentRunWindow,
        next: CanonicalTimesheetPaymentRunWindow,
        existingHistory: [CanonicalPaymentRunHistoryWindow],
        recordedAtDayKey: String
    ) -> [CanonicalPaymentRunHistoryWindow]? {
        struct Input: Codable {
            var previous: CanonicalTimesheetPaymentRunWindow
            var next: CanonicalTimesheetPaymentRunWindow
            var existingHistory: [CanonicalPaymentRunHistoryWindow]
            var recordedAtDayKey: String
        }
        return decode(
            [CanonicalPaymentRunHistoryWindow].self,
            function: "paymentRunHistoryAfterChange",
            arguments: [Input(
                previous: previous,
                next: next,
                existingHistory: existingHistory,
                recordedAtDayKey: recordedAtDayKey
            )]
        )
    }

    static func canReviewUserTimesheets(_ role: CanonicalStaffAccountRole) -> Bool? {
        decode(Bool.self, function: "canReviewUserTimesheets", arguments: [role])
    }

    static func seesEveryUserTimesheet(_ role: CanonicalStaffAccountRole) -> Bool? {
        decode(Bool.self, function: "seesEveryUserTimesheet", arguments: [role])
    }

    /// `organizations/{orgId}/timesheetExports/{stamp}_{file}`. Nil when the script did not answer.
    static func timesheetExportStoragePath(organizationId: String, fileName: String, stampSeconds: Int) -> String? {
        guard let path = decode(
            String.self,
            function: "timesheetExportStoragePath",
            arguments: [organizationId, fileName, stampSeconds]
        ), !path.isEmpty else {
            return nil
        }
        return path
    }

    private struct CanonicalTimesheetPeriodInput: Codable {
        var paymentRunMode: String
        var ranges: [CanonicalPaymentRunRange]
        var recurringRunStartDay: String
        var recurringRunEndDay: String
        var referenceDayKey: String
        var timeZone: String
    }

    private struct CanonicalResolveTimesheetPeriodInput: Codable {
        var storedStartDayKey: String
        var storedEndDayKey: String?
        var currentPeriod: CanonicalTimesheetPeriod
    }

    /// Next payment day on or after the period end, in `Europe/London` unless another zone is passed.
    /// Nil when the script did not answer.
    static func paymentDateAfterPeriodEnd(
        periodEndDayKey: String,
        paymentDays: [Int],
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> String? {
        decode(
            String.self,
            function: "paymentDateAfterPeriodEnd",
            arguments: [periodEndDayKey, paymentDays, timeZone]
        )
    }

    /// Stored 1–31 day, wrapping the 31-day cycle. Nil when the script did not answer.
    static func monthDayOffsetBefore(paymentDay: Int, daysBefore: Int) -> Int? {
        decode(Int.self, function: "monthDayOffsetBefore", arguments: [paymentDay, daysBefore])
    }

    /// Weekday that many days before `weekday`. Nil when the script did not answer.
    static func weekdayOffsetBefore(weekday: String, daysBefore: Int) -> String? {
        decode(String.self, function: "weekdayOffsetBefore", arguments: [weekday, daysBefore])
    }

    static func canViewStaffWarnings(_ role: CanonicalStaffAccountRole) -> Bool {
        decode(Bool.self, function: "canViewStaffWarnings", arguments: [role]) ?? false
    }

    static func isStaffAccount(_ role: CanonicalStaffAccountRole) -> Bool {
        decode(Bool.self, function: "isStaffAccount", arguments: [role]) ?? false
    }

    /// Job quote and order history: every admin and manager, never operative mode, not the Wholesalers toggle.
    static func canViewMaterialOrderHistory(_ role: CanonicalStaffAccountRole) -> Bool {
        decode(Bool.self, function: "canViewMaterialOrderHistory", arguments: [role]) ?? false
    }

    static func seesEveryJob(_ role: CanonicalStaffAccountRole) -> Bool {
        decode(Bool.self, function: "seesEveryJob", arguments: [role]) ?? false
    }

    /// Every admin and every manager. Operative mode wins over a stale admin or manager flag.
    static func canSeeVariations(_ role: CanonicalStaffAccountRole) -> Bool {
        decode(Bool.self, function: "canSeeVariations", arguments: [role]) ?? false
    }

    /// Admin and super admin only. Managers see variations; they do not manage the tracker.
    static func canManageVariationTracker(_ role: CanonicalStaffAccountRole) -> Bool {
        decode(Bool.self, function: "canManageVariationTracker", arguments: [role]) ?? false
    }

    static func canEditWorkCatalogue(
        _ role: CanonicalStaffAccountRole,
        catalogue: String,
        projects: Bool,
        smallWorks: Bool
    ) -> Bool {
        struct Toggles: Codable {
            var projects: Bool
            var smallWorks: Bool
        }
        return decode(
            Bool.self,
            function: "canEditWorkCatalogue",
            arguments: [role, catalogue, Toggles(projects: projects, smallWorks: smallWorks)]
        ) ?? false
    }

    static func receivesJobNotification(
        userId: String,
        role: CanonicalStaffAccountRole,
        assignedManagerUserIds: [String],
        lineManagerUserIds: [String] = []
    ) -> Bool {
        struct Input: Codable {
            var userId: String
            var role: CanonicalStaffAccountRole
            var assignedManagerUserIds: [String]
            var lineManagerUserIds: [String]
        }
        return decode(
            Bool.self,
            function: "receivesJobNotification",
            arguments: [Input(
                userId: userId,
                role: role,
                assignedManagerUserIds: assignedManagerUserIds,
                lineManagerUserIds: lineManagerUserIds
            )]
        ) ?? false
    }

    // MARK: - Annual leave allowance

    struct CanonicalAnnualLeaveAllowanceCopy: Codable, Equatable, Sendable {
        var toggleTitle: String
        var toggleDescription: String
        var toggleNote: String
        var remainingTitle: String
        var remainingNote: String
    }

    struct CanonicalLeaveYearBounds: Codable, Equatable, Sendable {
        var startDayKey: String
        var endDayKey: String
        var yearKey: String
    }

    struct CanonicalLeaveBooking: Codable, Equatable, Sendable {
        var startDayKey: String
        var endDayKey: String
        var timeSlot: String?
        var status: String?
    }

    struct CanonicalAnnualLeaveBalance: Codable, Equatable, Sendable {
        var hasAllowance: Bool
        var startDayKey: String
        var endDayKey: String
        var yearKey: String
        var taken: Double
        var pending: Double
        var usedThisYear: Double
        var daysPerYear: Double
        var carriedForward: Double
        var yearAllowance: Double?
        var remaining: Double?
    }

    struct CanonicalRemainingOverride: Codable, Equatable, Sendable {
        var annualLeaveYearAllowance: Double
        var annualLeaveYearAllowanceKey: String
    }

    static func annualLeaveAllowanceCopy() -> CanonicalAnnualLeaveAllowanceCopy? {
        constant("ANNUAL_LEAVE_ALLOWANCE_COPY", as: CanonicalAnnualLeaveAllowanceCopy.self)
    }

    static func hasAnnualLeaveAllowance(_ enabled: Bool?) -> Bool {
        decode(Bool.self, function: "hasAnnualLeaveAllowance", arguments: [enabled]) ?? (enabled != false)
    }

    static func snapLeaveDays(_ value: Double) -> Double {
        decode(Double.self, function: "snapLeaveDays", arguments: [value]) ?? value
    }

    static func leaveYearBounds(startMonth: Int?, endMonth: Int?, onDayKey: String) -> CanonicalLeaveYearBounds? {
        let input = CanonicalLeaveYearInput(startMonth: startMonth, endMonth: endMonth, onDayKey: onDayKey)
        return decode(CanonicalLeaveYearBounds.self, function: "leaveYearBounds", arguments: [input])
    }

    static func annualLeaveBalance(
        annualLeaveEnabled: Bool?,
        daysPerYear: Double?,
        startMonth: Int?,
        endMonth: Int?,
        orgDaysPerYear: Double?,
        orgStartMonth: Int?,
        orgEndMonth: Int?,
        carriesOver: Bool?,
        yearAllowance: Double?,
        yearAllowanceKey: String?,
        bookings: [CanonicalLeaveBooking],
        onDayKey: String,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> CanonicalAnnualLeaveBalance? {
        let input = CanonicalAnnualLeaveBalanceInput(
            annualLeaveEnabled: annualLeaveEnabled,
            daysPerYear: daysPerYear,
            startMonth: startMonth,
            endMonth: endMonth,
            orgDaysPerYear: orgDaysPerYear,
            orgStartMonth: orgStartMonth,
            orgEndMonth: orgEndMonth,
            carriesOver: carriesOver,
            yearAllowance: yearAllowance,
            yearAllowanceKey: yearAllowanceKey,
            bookings: bookings,
            onDayKey: onDayKey,
            timeZone: timeZone
        )
        return decode(CanonicalAnnualLeaveBalance.self, function: "annualLeaveBalance", arguments: [input])
    }

    static func applyRemainingOverride(remaining: Double, taken: Double, pending: Double, yearKey: String) -> CanonicalRemainingOverride? {
        let input = CanonicalRemainingOverrideInput(remaining: remaining, taken: taken, pending: pending, yearKey: yearKey)
        return decode(CanonicalRemainingOverride.self, function: "applyRemainingOverride", arguments: [input])
    }

    static func dayKey(for date: Date, calendar: Calendar = businessCalendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 1970, parts.month ?? 1, parts.day ?? 1)
    }

    // MARK: - Material search

    struct CanonicalMaterialRecord: Codable, Equatable, Sendable {
        var name: String
        var brand: String
        var productCode: String
        var category: String
        var size: String
        var length: String

        init(
            name: String = "",
            brand: String = "",
            productCode: String = "",
            category: String = "",
            size: String = "",
            length: String = ""
        ) {
            self.name = name
            self.brand = brand
            self.productCode = productCode
            self.category = category
            self.size = size
            self.length = length
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
            brand = try container.decodeIfPresent(String.self, forKey: .brand) ?? ""
            productCode = try container.decodeIfPresent(String.self, forKey: .productCode) ?? ""
            category = try container.decodeIfPresent(String.self, forKey: .category) ?? ""
            size = try container.decodeIfPresent(String.self, forKey: .size) ?? ""
            length = try container.decodeIfPresent(String.self, forKey: .length) ?? ""
        }
    }

    struct CanonicalMaterialSearchHit: Codable, Equatable, Sendable {
        var index: Int
        var score: Double
    }

    static func tokenizeMaterialSearch(_ query: String) -> [String] {
        decode([String].self, function: "tokenizeMaterialSearch", arguments: [query]) ?? []
    }

    static func normalizeMaterialSearchText(_ value: String) -> String {
        decode(String.self, function: "normalizeMaterialSearchText", arguments: [value]) ?? ""
    }

    static func materialSearchScore(query: String, record: CanonicalMaterialRecord) -> Double {
        decode(Double.self, function: "materialSearchScore", arguments: [query, record]) ?? 0
    }

    static func materialRecordMatches(query: String, record: CanonicalMaterialRecord) -> Bool {
        decode(Bool.self, function: "materialRecordMatches", arguments: [query, record]) ?? false
    }

    static func catalogueRecordFromItem(_ item: CanonicalMaterialRecord) -> CanonicalMaterialRecord? {
        decode(CanonicalMaterialRecord.self, function: "catalogueRecordFromItem", arguments: [item])
    }

    /// Indexes from `rankMaterialRecords`. Nil means the script did not run.
    /// `limit` of nil or 0 returns every hit. An empty query returns every index in the original order.
    /// `cacheIdentity` keeps that record list in the script between keystrokes. Pass the same
    /// identity only when `records` is the same list. A nil identity installs the list every call.
    static func rankMaterialRecords(
        query: String,
        records: [CanonicalMaterialRecord],
        limit: Int? = nil,
        cacheIdentity: Int? = nil
    ) -> [CanonicalMaterialSearchHit]? {
        if !installMaterialSearchRecords(records, cacheIdentity: cacheIdentity) {
            return nil
        }
        guard let queryJSON = jsonFragment(query) else { return nil }
        let call: String
        if let limit, limit > 0 {
            call = "ProjectPlannerCanonical.rankMaterialRecords(\(queryJSON), ProjectPlannerCanonical.__materialSearchRecords, \(limit))"
        } else {
            call = "ProjectPlannerCanonical.rankMaterialRecords(\(queryJSON), ProjectPlannerCanonical.__materialSearchRecords)"
        }
        return decodeExpression([CanonicalMaterialSearchHit].self, call)
    }

    /// Puts `records` in the script once for this identity. Later searches with the same identity
    /// only send the query.
    @discardableResult
    static func installMaterialSearchRecords(
        _ records: [CanonicalMaterialRecord],
        cacheIdentity: Int?
    ) -> Bool {
        if let cacheIdentity, cacheIdentity == installedMaterialSearchIdentity { return true }
        guard let json = jsonFragment(records),
              evaluate("ProjectPlannerCanonical.__materialSearchRecords = \(json); true")?.toBool() == true else {
            return false
        }
        installedMaterialSearchIdentity = cacheIdentity
        return true
    }

    private static var installedMaterialSearchIdentity: Int?
    private static var materialSearchIdentitySerial = 0

    // MARK: - Qualification library search

    struct CanonicalQualificationSearchRecord: Codable, Equatable, Sendable {
        var name: String
        var code: String
        var awardingBody: String
        var section: String
        var subsection: String
        var notes: String

        init(
            name: String = "",
            code: String = "",
            awardingBody: String = "",
            section: String = "",
            subsection: String = "",
            notes: String = ""
        ) {
            self.name = name
            self.code = code
            self.awardingBody = awardingBody
            self.section = section
            self.subsection = subsection
            self.notes = notes
        }
    }

    struct CanonicalQualificationSearchHit: Codable, Equatable, Sendable {
        var index: Int
        var score: Double
    }

    struct CanonicalQualificationFilterChip: Codable, Equatable, Sendable {
        var key: String
        var label: String
        var count: Int
    }

    static let qualificationFilterAll = "All"
    static let qualificationFilterOther = "Other"

    struct CanonicalAssignedQualificationRow: Codable, Equatable, Sendable {
        var id: String
        var name: String
        var hasEndDate: Bool
        var createdAtIso: String
        var updatedAtIso: String
        var endDateIso: String?
    }

    struct CanonicalOperativeQualificationMaps: Codable, Equatable, Sendable {
        var qualifications: [CanonicalAssignedQualificationRow]
        var qualificationExpiryDates: [String: String]
        var qualificationCertificateURLs: [String: String]
    }

    struct CanonicalOperativeQualificationNext: Codable, Equatable, Sendable {
        var qualifications: [CanonicalAssignedQualificationRow]
        var qualificationExpiryDates: [String: String]
        var qualificationCertificateURLs: [String: String]
        var removedCertificateIds: [String]
    }

    struct CanonicalOperativeQualificationMergeInput: Encodable, Sendable {
        var previous: CanonicalOperativeQualificationMaps?
        var next: CanonicalOperativeQualificationNext
    }

    /// Assignment row written on the operative: id, name, hasEndDate, timestamps, optional endDate.
    static func assignedQualificationWriteFields(_ row: CanonicalAssignedQualificationRow) -> CanonicalAssignedQualificationRow? {
        decode(CanonicalAssignedQualificationRow.self, function: "assignedQualificationWriteFields", arguments: [row])
    }

    /// Case-insensitive lookup of a certificate download URL.
    static func qualificationCertificateUrl(urls: [String: String], qualificationId: String) -> String? {
        decode(String.self, function: "qualificationCertificateUrl", arguments: [urls, qualificationId])
    }

    static func mergeQualificationCertificateUrls(
        existing: [String: String],
        uploaded: [String: String],
        removedIds: [String] = []
    ) -> [String: String]? {
        decode(
            [String: String].self,
            function: "mergeQualificationCertificateUrls",
            arguments: [existing, uploaded, removedIds]
        )
    }

    static func removedQualificationCertificateIds(
        previousUrls: [String: String],
        nextUrls: [String: String],
        assignedIds: [String]
    ) -> [String]? {
        decode(
            [String].self,
            function: "removedQualificationCertificateIds",
            arguments: [previousUrls, nextUrls, assignedIds]
        )
    }

    /// Previous assignments not in `next` are kept. Certificate URLs merge; `removedCertificateIds` deletes only those keys.
    static func mergeOperativeQualificationWrite(
        _ input: CanonicalOperativeQualificationMergeInput
    ) -> CanonicalOperativeQualificationMaps? {
        decode(
            CanonicalOperativeQualificationMaps.self,
            function: "mergeOperativeQualificationWrite",
            arguments: [input]
        )
    }

    /// `organizations/{orgId}/operatives/{operativeId}/qualifications/{qualificationId}/certificates/{fileName}`.
    static func qualificationCertificateStoragePath(
        organizationId: String,
        operativeId: String,
        qualificationId: String,
        fileName: String
    ) -> String? {
        struct Input: Encodable {
            var organizationId: String
            var operativeId: String
            var qualificationId: String
            var fileName: String
        }
        return decode(
            String.self,
            function: "qualificationCertificateStoragePath",
            arguments: [Input(
                organizationId: organizationId,
                operativeId: operativeId,
                qualificationId: qualificationId,
                fileName: fileName
            )]
        )
    }

    static func date(fromIso value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }

    static func tokenizeQualificationSearch(_ query: String) -> [String] {
        decode([String].self, function: "tokenizeQualificationSearch", arguments: [query]) ?? []
    }

    static func qualificationSearchScore(query: String, record: CanonicalQualificationSearchRecord) -> Double {
        decode(Double.self, function: "qualificationSearchScore", arguments: [query, record]) ?? 0
    }

    static func qualificationMatchesSection(section: String, wanted: String) -> Bool {
        decode(Bool.self, function: "qualificationMatchesSection", arguments: [["section": section], wanted]) ?? false
    }

    static func qualificationSectionChipLabel(_ section: String) -> String {
        decode(String.self, function: "qualificationSectionChipLabel", arguments: [section]) ?? section
    }

    static func qualificationLibraryFilterChips(
        _ records: [CanonicalQualificationSearchRecord]
    ) -> [CanonicalQualificationFilterChip]? {
        decode([CanonicalQualificationFilterChip].self, function: "qualificationLibraryFilterChips", arguments: [records])
    }

    /// Indexes from `rankQualificationRecords`. Nil means the script did not run.
    /// `limit` of nil or 0 returns every hit. An empty query keeps the original order inside the section.
    static func rankQualificationRecords(
        query: String,
        records: [CanonicalQualificationSearchRecord],
        limit: Int? = nil,
        section: String? = nil
    ) -> [CanonicalQualificationSearchHit]? {
        decode(
            [CanonicalQualificationSearchHit].self,
            function: "rankQualificationRecords",
            arguments: [query, records, limit, section]
        )
    }

    /// An identity that will not collide with another catalogue list in this process.
    static func makeMaterialSearchCacheIdentity() -> Int {
        materialSearchIdentitySerial &+= 1
        return materialSearchIdentitySerial
    }

    /// Applies the script's indexes. Does not score or drop rows itself.
    static func rankedItems<T>(
        _ items: [T],
        query: String,
        limit: Int? = nil,
        cacheIdentity: Int? = nil,
        record: (T) -> CanonicalMaterialRecord
    ) -> [T] {
        let records = items.map(record)
        guard let hits = rankMaterialRecords(
            query: query,
            records: records,
            limit: limit,
            cacheIdentity: cacheIdentity
        ) else { return [] }
        return hits.compactMap { hit in
            items.indices.contains(hit.index) ? items[hit.index] : nil
        }
    }

    // MARK: - File reports

    /// Input for `fileReportWriteFields` (`FileReportInput` in the script).
    struct CanonicalFileReportInput: Codable, Equatable, Sendable {
        var organizationId: String
        var storagePath: String
        var surface: String
        var parentId: String
        var fileName: String
        var reason: String
        var details: String
        var reportedByUserId: String
    }

    /// What `fileReportWriteFields` answered: the document fields, or the script's refusal code.
    enum CanonicalFileReportWrite {
        case fields([String: Any])
        case refused(String)
    }

    /// `organizations/{orgId}/fileReports` document fields without `createdAt`, or the refusal.
    /// Nil when the script did not answer.
    static func fileReportWriteFields(_ input: CanonicalFileReportInput) -> CanonicalFileReportWrite? {
        guard let json = jsonFragment(input),
              let result = objectDictionary("ProjectPlannerCanonical.fileReportWriteFields(\(json))") else {
            return nil
        }
        if result["ok"] as? Bool == true, let fields = result["fields"] as? [String: Any] {
            return .fields(fields)
        }
        return .refused(result["error"] as? String ?? "")
    }

    static func fileReportCollectionPath(organizationId: String) -> String? {
        decode(String.self, function: "fileReportCollectionPath", arguments: [organizationId])
    }

    /// Storage object path from a download URL, gs:// URL or bare path. Nil when it is not one.
    static func fileReportStoragePath(_ fileRef: String?) -> String? {
        decode(String.self, function: "fileReportStoragePath", arguments: [fileRef])
    }

    static func fileReportReasonCopy(_ reason: String) -> String? {
        decode(String.self, function: "fileReportReasonCopy", arguments: [reason])
    }

    static func fileReportStatusCopy(_ status: String) -> String? {
        decode(String.self, function: "fileReportStatusCopy", arguments: [status])
    }

    static func canReviewFileReports(_ role: CanonicalStaffAccountRole) -> Bool? {
        decode(Bool.self, function: "canReviewFileReports", arguments: [role])
    }

    private struct CanonicalFileReportReviewInput: Codable {
        var status: String
        var reviewedByUserId: String
    }

    /// Review fields without `reviewedAt`. Nil for a status other than reviewed/removed or a blank reviewer.
    static func fileReportReviewWriteFields(status: String, reviewedByUserId: String) -> [String: Any]? {
        guard let json = jsonFragment(CanonicalFileReportReviewInput(status: status, reviewedByUserId: reviewedByUserId)) else {
            return nil
        }
        return objectDictionary("ProjectPlannerCanonical.fileReportReviewWriteFields(\(json))")
    }

    /// Reason codes in script order. Nil when the script did not answer — do not invent a list.
    static var fileReportReasons: [String]? {
        constant("FILE_REPORT_REASONS", as: [String].self)
    }

    static var fileReportSurfaces: [String]? {
        constant("FILE_REPORT_SURFACES", as: [String].self)
    }

    static var fileReportDetailsMax: Int? {
        constant("FILE_REPORT_DETAILS_MAX", as: Int.self)
    }

    static var fileReportLinkLabel: String? {
        constant("FILE_REPORT_LINK_LABEL", as: String.self)
    }

    static var fileReportSentCopy: String? {
        constant("FILE_REPORT_SENT_COPY", as: String.self)
    }

    // MARK: - Sensitive profile (UTR and VAT number)

    struct CanonicalSensitiveProfile: Codable, Equatable, Sendable {
        var utrNumber: String
        var vatNumber: String
        /// "private", "legacy", or "none".
        var source: String
    }

    struct CanonicalSensitiveProfileWrite: Codable, Equatable, Sendable {
        struct Fields: Codable, Equatable, Sendable {
            var utrNumber: String
            var vatNumber: String
            var updatedByUserId: String
        }
        var ok: Bool
        var fields: Fields?
        var error: String?
    }

    private struct SensitiveViewerInput: Encodable {
        var viewerRole: CanonicalStaffAccountRole
        var viewerUserId: String
        var subjectUserId: String
    }

    private struct SensitiveWriteInput: Encodable {
        var utrNumber: String
        var vatNumber: String
        var updatedByUserId: String
    }

    private struct SensitiveExportInput: Encodable {
        var requested: Bool
        var canView: Bool
    }

    /// The person themselves, or an admin / super admin not in operative mode.
    static func canViewSensitiveProfile(viewerRole: CanonicalStaffAccountRole, viewerUserId: String, subjectUserId: String) -> Bool {
        let input = SensitiveViewerInput(viewerRole: viewerRole, viewerUserId: viewerUserId, subjectUserId: subjectUserId)
        return decode(Bool.self, function: "canViewSensitiveProfile", arguments: [input]) ?? false
    }

    static func maskSensitiveValue(_ value: String?) -> String? {
        decode(String.self, function: "maskSensitiveValue", arguments: [value ?? ""])
    }

    /// Only the string fields of each document are passed. A non-nil `privateDoc` means the private document exists.
    static func resolveSensitiveProfile(privateDoc: [String: Any]?, legacyUser: [String: Any]?) -> CanonicalSensitiveProfile? {
        func strings(_ doc: [String: Any]?) -> [String: Any]? {
            guard let doc else { return nil }
            var out: [String: Any] = [:]
            for key in ["utrNumber", "vatNumber"] {
                if let text = doc[key] as? String { out[key] = text }
            }
            return out
        }
        let privateJSON = strings(privateDoc).flatMap { jsonObjectFragment($0) } ?? "null"
        let legacyJSON = strings(legacyUser).flatMap { jsonObjectFragment($0) } ?? "null"
        return decodeExpression(
            CanonicalSensitiveProfile.self,
            "ProjectPlannerCanonical.resolveSensitiveProfile({ privateDoc: \(privateJSON), legacyUser: \(legacyJSON) })"
        )
    }

    static func sensitiveProfileWriteFields(utrNumber: String?, vatNumber: String?, updatedByUserId: String) -> CanonicalSensitiveProfileWrite? {
        let input = SensitiveWriteInput(utrNumber: utrNumber ?? "", vatNumber: vatNumber ?? "", updatedByUserId: updatedByUserId)
        return decode(CanonicalSensitiveProfileWrite.self, function: "sensitiveProfileWriteFields", arguments: [input])
    }

    static func exportIncludesSensitiveFields(requested: Bool, canView: Bool) -> Bool {
        decode(Bool.self, function: "exportIncludesSensitiveFields", arguments: [SensitiveExportInput(requested: requested, canView: canView)]) ?? false
    }

    static func sensitiveProfileDocPath(userId: String) -> String? {
        decode(String.self, function: "sensitiveProfileDocPath", arguments: [userId])
    }

    static var sensitiveProfileDocId: String? {
        constant("SENSITIVE_PROFILE_DOC_ID", as: String.self)
    }

    static var sensitiveHeldByAdminCopy: String? {
        constant("SENSITIVE_HELD_BY_ADMIN_COPY", as: String.self)
    }

    static var sensitiveExportOptionLabel: String? {
        constant("SENSITIVE_EXPORT_OPTION_LABEL", as: String.self)
    }

    static var sensitiveValueMax: Int? {
        constant("SENSITIVE_VALUE_MAX", as: Int.self)
    }

    // MARK: - Script surface

    /// The rulebook the packed script was built from (`rulebookStamp()`): the `Version:` of web
    /// `docs/RULEBOOK.md` and that file's sha256. `RulebookParityTests` compares it with the mirror.
    struct RulebookStamp: Codable, Equatable, Sendable {
        let version: String
        let sha256: String
    }

    static func rulebookStamp() -> RulebookStamp? {
        decodeExpression(RulebookStamp.self, "ProjectPlannerCanonical.rulebookStamp()")
    }

    /// Names the packed script exports.
    static func exportNames() -> [String] {
        evaluate("Object.keys(ProjectPlannerCanonical)")?.toArray()?.compactMap { $0 as? String } ?? []
    }

    /// `typeof` for one export, or nil when the script did not load.
    static func exportKind(_ name: String) -> String? {
        guard let json = jsonFragment(name) else { return nil }
        return evaluate("typeof ProjectPlannerCanonical[\(json)]")?.toString()
    }

    /// A constant the script exports, decoded.
    static func constant<T: Decodable>(_ name: String, as type: T.Type) -> T? {
        guard let json = jsonFragment(name) else { return nil }
        return decodeExpression(type, "ProjectPlannerCanonical[\(json)]")
    }

    // MARK: - Call by name (JSON in, JSON out)

    /// Calls `ProjectPlannerCanonical[name](...arguments)` and returns its JSON result: a dictionary,
    /// array, string, number, `Bool`, or `NSNull` for `null`. Nil when the script did not run or threw.
    /// The shared parity fixture (`CanonicalParityFixture.json`) and the typed wrappers below use it.
    static func callJSON(_ function: String, arguments: [Any]) -> Any? {
        // Performance (owner report 29 Nov, "Timesheets very laggy"): the timesheet screens ask these pure rules many
        // times per render with the same large inputs (every booking, line and sheet). Their answer depends only on
        // the arguments (no clock), so it is kept by a digest of the argument text and the script is not run again.
        // The arguments are serialised once (sorted keys) and that same text is what the script receives; object key
        // order from iOS was never fixed (dictionaries), so no rule depends on it.
        guard memoizedFunctions.contains(function) else { return callJSONUncached(function, arguments: arguments) }
        guard JSONSerialization.isValidJSONObject(arguments),
              let argsData = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]),
              let argsJSON = String(data: argsData, encoding: .utf8) else {
            return callJSONUncached(function, arguments: arguments)
        }
        return pureAnswerMemo.value(for: memoDigestKey(function, argumentsJSON: argsJSON)) {
            evaluateJSONCall(function, argumentsJSON: argsJSON).map { RulebookPureAnswer(value: $0) }
        }?.value
    }

    /// The memo key: the rule's name and the SHA-256 of its argument text (a few dozen bytes, whatever the inputs).
    static func memoDigestKey(_ function: String, argumentsJSON: String) -> String {
        let digest = SHA256.hash(data: Data(argumentsJSON.utf8))
        return function + "|" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// The rules whose answers `callJSON` keeps: pure functions of their arguments (none reads the clock), asked
    /// repeatedly by the timesheet screens and the tab bar.
    static let memoizedFunctions: Set<String> = [
        "signedTimesheetBookingChanges",
        "signedTimesheetChangeDetails",
        "timesheetChangesWithLateExtras",
        "timesheetLineDisplayOrder",
        "timesheetLineIsEmptyStandardPart",
        "overlappingBookingIds",
        "bookingIdsForAccount",
        "timesheetLeaveLines",
        "timesheetLateExtrasSummary",
        "timesheetInvoiceRows",
        "timesheetRevisionDue",
        "timesheetNextStep",
        "timesheetCorrectionOption",
        "timesheetListBucket",
        "signedTimesheetActions",
        "timesheetSnapshotNeedsRebuild",
        "timesheetMakeChangesAction",
        "timesheetSheetChangedByReviewer",
        "parseTimesheetStatusFields",
        "signedTimesheetChangesWithPayMarker",
        "timesheetReviewerChangesForPerson",
        "ownTimesheetManagerBookings",
        // RULEBOOK 1.119.0 §35: asked several times per render by the tab bar, main menu and Home tiles.
        "navigationPages",
        // RULEBOOK 1.204.0 §4.5: the current pay run, asked by the same three and by My Timesheets.
        "paymentRunHoldingDay",
    ]

    /// A script answer (plain JSON objects, never mutated) carried through the memo.
    struct RulebookPureAnswer: @unchecked Sendable {
        let value: Any
    }

    private static let pureAnswerMemo = RulebookLRUMemo<RulebookPureAnswer>(limit: 64)

    /// `callJSON` without the memo (every call runs the script).
    static func callJSONUncached(_ function: String, arguments: [Any]) -> Any? {
        guard JSONSerialization.isValidJSONObject(arguments),
              let argsData = try? JSONSerialization.data(withJSONObject: arguments),
              let argsJSON = String(data: argsData, encoding: .utf8) else {
            return nil
        }
        return evaluateJSONCall(function, argumentsJSON: argsJSON)
    }

    /// `callJSON` for a rule that takes one input object holding a `Map` (web passes `Map<string, string>`, which JSON
    /// cannot carry): each key of `input` named in `mapKeys` whose value is a JSON object becomes
    /// `new Map(Object.entries(value))` before the call. Nothing else is changed. Not memoised.
    static func callJSON(_ function: String, input: [String: Any], mapKeys: [String]) -> Any? {
        guard JSONSerialization.isValidJSONObject(input), JSONSerialization.isValidJSONObject(mapKeys),
              let inputData = try? JSONSerialization.data(withJSONObject: input),
              let inputJSON = String(data: inputData, encoding: .utf8),
              let keysData = try? JSONSerialization.data(withJSONObject: mapKeys),
              let keysJSON = String(data: keysData, encoding: .utf8),
              let nameJSON = jsonFragment(function),
              let value = evaluate(
                "(function(){var f=ProjectPlannerCanonical[\(nameJSON)];if(typeof f!=='function')return undefined;var i=\(inputJSON);var k=\(keysJSON);for(var n=0;n<k.length;n++){var v=i[k[n]];if(v&&typeof v==='object'&&!Array.isArray(v))i[k[n]]=new Map(Object.entries(v));}var r=f(i);return JSON.stringify(r===undefined?null:r);})()"
              ),
              value.isString,
              let text = value.toString(),
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        return object
    }

    /// Runs `ProjectPlannerCanonical[name]` on arguments already serialised as a JSON array.
    private static func evaluateJSONCall(_ function: String, argumentsJSON argsJSON: String) -> Any? {
        guard let nameJSON = jsonFragment(function),
              let value = evaluate(
                "(function(){var f=ProjectPlannerCanonical[\(nameJSON)];if(typeof f!=='function')return undefined;var r=f.apply(null,\(argsJSON));return JSON.stringify(r===undefined?null:r);})()"
              ),
              value.isString,
              let text = value.toString(),
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return nil
        }
        return object
    }

    // MARK: - One pipeline (roster, download start, jobs, person-day items, clashes, resolutions)

    /// `rosterPeople`: one row per kept `users` document (folded same-email ids in `sameEmailUserIds`),
    /// and `userIdAliases`, every folded id → the id kept for that email.
    static func rosterPeople(_ users: [[String: Any]]) -> (people: [[String: Any]], userIdAliases: [String: String])? {
        guard let result = callJSON("rosterPeople", arguments: [users]) as? [String: Any],
              let people = result["people"] as? [[String: Any]] else { return nil }
        return (people, result["userIdAliases"] as? [String: String] ?? [:])
    }

    /// `bookingLoadStart`: the first day to download bookings from, and whether that moved the download back.
    /// `startDayKey` nil means the whole collection.
    static func bookingLoadStart(
        loadedFromDayKey: String?,
        fullHistory: Bool = false,
        neededDayKeys: [String]
    ) -> (startDayKey: String?, reload: Bool)? {
        let input: [String: Any] = [
            "loadedFromDayKey": loadedFromDayKey ?? NSNull(),
            "fullHistory": fullHistory,
            "neededDayKeys": neededDayKeys
        ]
        guard let row = callJSON("bookingLoadStart", arguments: [input]) as? [String: Any] else { return nil }
        return (row["startDayKey"] as? String, (row["reload"] as? Bool) ?? false)
    }

    /// `workDocuments`: every job document from both collections, placeholders and exact duplicate ids removed.
    static func workDocuments(projects: [[String: Any]], smallWorks: [[String: Any]]) -> [[String: Any]]? {
        callJSON("workDocuments", arguments: [projects, smallWorks]) as? [[String: Any]]
    }

    /// `workStatusOn`: `active`, `upcoming`, `completed`, or `inactive` on `dayKey`.
    static func workStatusOn(isLive: Bool, startDayKey: String, endDayKey: String, dayKey: String) -> String? {
        let job: [String: Any] = ["isLive": isLive, "startDayKey": startDayKey, "endDayKey": endDayKey]
        return callJSON("workStatusOn", arguments: [job, dayKey]) as? String
    }

    /// `isWorkLiveOn`: the job runs on `dayKey`.
    static func isWorkLiveOn(isLive: Bool, startDayKey: String, endDayKey: String, dayKey: String) -> Bool? {
        let job: [String: Any] = ["isLive": isLive, "startDayKey": startDayKey, "endDayKey": endDayKey]
        return callJSON("isWorkLiveOn", arguments: [job, dayKey]) as? Bool
    }

    /// `personDayItems`: every manager and operative booking of each manager or admin, per person and day.
    static func personDayItems(_ input: [String: Any]) -> [[String: Any]]? {
        callJSON("personDayItems", arguments: [input]) as? [[String: Any]]
    }

    /// `managerClashGroups`: person-days whose bookings overlap, with `pairKey`, `bookingAId`, `bookingBId`, `resolutionKey`.
    static func managerClashGroups(_ input: [String: Any]) -> [[String: Any]]? {
        callJSON("managerClashGroups", arguments: [input]) as? [[String: Any]]
    }

    /// `clashPairKey`: the two pair ids sorted and joined; the `acceptedBookingClashes` document id.
    static func clashPairKey(_ a: String, _ b: String) -> String? {
        callJSON("clashPairKey", arguments: [a, b]) as? String
    }

    /// `isClashAccepted`: a saved `acceptedBookingClashes` row covers these two bookings.
    static func isClashAccepted(_ a: String, _ b: String, accepted: [[String: Any]]) -> Bool? {
        callJSON("isClashAccepted", arguments: [a, b, accepted]) as? Bool
    }

    /// `acceptedClashWriteFields`: the `acceptedBookingClashes` document to write (add `acceptedAt` as a Timestamp).
    /// Nil when the script refused it (same booking twice, no signed-in user) or did not run.
    static func acceptedClashWriteFields(bookingAId: String, bookingBId: String, acceptedByUserId: String) -> (documentId: String, fields: [String: Any])? {
        let input: [String: Any] = ["bookingAId": bookingAId, "bookingBId": bookingBId, "acceptedByUserId": acceptedByUserId]
        return documentWrite(callJSON("acceptedClashWriteFields", arguments: [input]))
    }

    /// `warningResolutionWriteFields`: the `warningResolutions` document to write (add `resolvedAt` as a Timestamp).
    /// Nil when the key cannot be a document id, the status is unknown, or the script did not run.
    static func warningResolutionWriteFields(resolutionKey: String, status: String, resolvedByUserId: String) -> (documentId: String, fields: [String: Any])? {
        let input: [String: Any] = ["resolutionKey": resolutionKey, "status": status, "resolvedByUserId": resolvedByUserId]
        return documentWrite(callJSON("warningResolutionWriteFields", arguments: [input]))
    }

    private static func documentWrite(_ result: Any?) -> (documentId: String, fields: [String: Any])? {
        guard let row = result as? [String: Any],
              let documentId = row["documentId"] as? String, !documentId.isEmpty,
              let fields = row["fields"] as? [String: Any] else { return nil }
        return (documentId, fields)
    }

    // MARK: - Call plumbing

    struct CanonicalSessionOrganizationChoice: Codable, Equatable, Sendable {
        var organizationId: String
        var persistOrganizationId: String?
    }

    private struct CanonicalRememberedOrganizationClearInput: Codable {
        var signedOutUserId: String?
        var nextUserId: String?
    }

    private struct CanonicalProvisionalOrganizationInput: Codable {
        var explicitOrganizationId: String?
        var rememberedOrganizationId: String?
        var documentOrganizationId: String?
    }

    private struct CanonicalOrgAccessProbeInput: Codable {
        var orgRead: String
        var membershipRead: String
        var listed: Bool
        var isCreator: Bool
    }

    private struct CanonicalSessionOrganizationInput: Codable {
        var explicitOrganizationId: String?
        var rememberedOrganizationId: String?
        var documentOrganizationId: String?
        var probes: [String: String]
    }

    private struct CanonicalSessionMembershipInput: Codable {
        var discoveredIds: [String]?
        var previousIds: [String]?
        var rememberedOrganizationId: String?
        var documentOrganizationId: String?
        var explicitOrganizationId: String?
        var discoveryIncomplete: Bool?
    }

    private struct CanonicalLeaveYearInput: Codable {
        var startMonth: Int?
        var endMonth: Int?
        var onDayKey: String
    }

    private struct CanonicalAnnualLeaveBalanceInput: Codable {
        var annualLeaveEnabled: Bool?
        var daysPerYear: Double?
        var startMonth: Int?
        var endMonth: Int?
        var orgDaysPerYear: Double?
        var orgStartMonth: Int?
        var orgEndMonth: Int?
        var carriesOver: Bool?
        var yearAllowance: Double?
        var yearAllowanceKey: String?
        var bookings: [CanonicalLeaveBooking]
        var onDayKey: String
        var timeZone: String
    }

    private struct CanonicalRemainingOverrideInput: Codable {
        var remaining: Double
        var taken: Double
        var pending: Double
        var yearKey: String
    }

    private struct CanonicalEmploymentUser: Codable {
        var employmentType: String?
        var employmentTypeTransitionFrom: String?
        var employmentTypeEffectiveAt: String?
    }

    private struct CanonicalEmploymentChangeInput: Codable {
        var previousType: String?
        var nextType: String?
        var previousTransitionFrom: String?
        var previousEffectiveAt: String?
        var effectiveAt: String
        var now: String
        var timeZone: String
    }

    private struct CanonicalEmploymentChangeWire: Codable {
        var employmentType: String
        var employmentTypeTransitionFrom: String?
        var employmentTypeEffectiveAt: String?
    }

    private struct CanonicalAccountFlags: Codable {
        var isSuperAdmin: Bool
        var role: String?
        var adminAccess: Bool
        var manager: Bool
        var operativeMode: Bool
    }

    private struct CanonicalNotificationDestinationInput: Codable {
        var type: String
        var relatedId: String?
        var dayKey: String?
        var catalogue: String?
        var role: String
        var deepLinkUserId: String?
    }

    private struct CanonicalTimesheetSubmissionDedupInput: Codable {
        var organizationId: String
        var paymentDayKey: String
        var runIndex: Int
        var userId: String
    }

    private static func parseScriptDate(_ text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: text) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text)
    }

    /// JSON of a script `Date`. Nil when the script returned null or an invalid instant.
    private static func scriptDate(from expression: String) -> Date? {
        guard let text = decodeExpression(String.self, expression) else { return nil }
        return parseScriptDate(text)
    }

    private struct SlotIntervalBooking: Codable, Hashable {
        var timeSlot: String?
        var workStartTime: String?
        var workEndTime: String?
    }

    private struct SlotIntervalKey: Hashable {
        let booking: SlotIntervalBooking
        let day: CanonicalStandardDayInput
    }

    /// Cache of script results keyed by the exact input. It stores what the script returned; it is
    /// not a second copy of the rule.
    private final class ResultMemo<Key: Hashable, Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var store: [Key: Value] = [:]
        private let limit = 512

        func value(for key: Key, compute: () -> Value?) -> Value? {
            lock.lock()
            let hit = store[key]
            lock.unlock()
            if let hit { return hit }
            guard let value = compute() else { return nil }
            lock.lock()
            if store.count >= limit { store.removeAll(keepingCapacity: true) }
            store[key] = value
            lock.unlock()
            return value
        }
    }

    private static let halfDayMemo = ResultMemo<CanonicalStandardDayInput, CanonicalHalfDayWindows>()
    private static let slotIntervalMemo = ResultMemo<SlotIntervalKey, CanonicalMinuteInterval>()
    private static let payrollHoursMemo = ResultMemo<CanonicalPayrollHoursInput, CanonicalPayrollHours>()

    /// Calls `ProjectPlannerCanonical.function(arguments…)` and decodes the JSON of its result.
    /// A `null` or `undefined` result decodes as nil.
    private static func decode<T: Decodable>(_ type: T.Type, function: String, arguments: [Encodable?]) -> T? {
        var fragments: [String] = []
        for argument in arguments {
            guard let fragment = jsonFragment(argument) else { return nil }
            fragments.append(fragment)
        }
        return decodeExpression(type, "ProjectPlannerCanonical.\(function)(\(fragments.joined(separator: ", ")))")
    }

    private static func objectDictionary(_ expression: String) -> [String: Any]? {
        guard let value = evaluate("JSON.stringify(\(expression))"), value.isString,
              let text = value.toString(), text != "null", text != "undefined",
              let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func decodeExpression<T: Decodable>(_ type: T.Type, _ expression: String) -> T? {
        guard let value = evaluate("JSON.stringify(\(expression))"), value.isString,
              let text = value.toString(), text != "null", text != "undefined",
              let data = text.data(using: .utf8) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func objectRows(call: String) -> [[String: Any]]? {
        guard let value = evaluate("ProjectPlannerCanonical.\(call)"), let raw = value.toArray() else { return nil }
        return raw.compactMap { item -> [String: Any]? in
            if let dict = item as? [String: Any] { return dict }
            guard let dict = item as? NSDictionary else { return nil }
            var out: [String: Any] = [:]
            for key in dict.allKeys {
                guard let name = key as? String, let value = dict[name] else { continue }
                out[name] = value
            }
            return out
        }
    }

    /// JSON text for one `Encodable` argument. `nil` becomes `null`.
    private static func jsonFragment(_ value: Encodable?) -> String? {
        guard let value else { return "null" }
        switch value {
        case let scalar as String:
            return jsonObjectFragment(scalar)
        case let scalar as Bool:
            return jsonObjectFragment(scalar)
        case let scalar as Int:
            return jsonObjectFragment(scalar)
        case let scalar as Double:
            return jsonObjectFragment(scalar)
        default:
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard let data = try? encoder.encode(AnyEncodable(value)) else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }

    /// JSON text for a plain JSON value (dictionary rows, arrays, or a scalar).
    private static func jsonObjectFragment(_ object: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed]) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private struct AnyEncodable: Encodable {
        let value: Encodable
        init(_ value: Encodable) { self.value = value }
        func encode(to encoder: Encoder) throws { try value.encode(to: encoder) }
    }

    static func isoString(from date: Date) -> String {
        scriptLock.lock()
        defer { scriptLock.unlock() }
        return iso8601.string(from: date)
    }

    static func date(fromDayKey key: String, calendar: Calendar = businessCalendar) -> Date? {
        let parts = key.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]) else {
            return nil
        }
        var components = DateComponents()
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        components.year = year
        components.month = month
        components.day = day
        return calendar.date(from: components).map { calendar.startOfDay(for: $0) }
    }

    private static func evaluate(_ source: String) -> JSValue? {
        scriptLock.lock()
        defer { scriptLock.unlock() }
        guard let context else { return nil }
        context.exception = nil
        let value = context.evaluateScript(source)
        if context.exception != nil {
            // Logged once by the exception handler; reading it again here could throw again.
            context.exception = nil
            return nil
        }
        return value
    }

    private static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()
}


/// A small memo that forgets the least recently used answer when full (never everything at once).
nonisolated final class RulebookLRUMemo<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var store: [String: Value] = [:]
    /// Keys, least recently used first.
    private var order: [String] = []
    let limit: Int

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return store.count
    }

    /// The kept answer for `key`, else `compute()` (run outside the lock) kept and returned. Nil is never kept.
    func value(for key: String, compute: () -> Value?) -> Value? {
        lock.lock()
        if let hit = store[key] {
            touch(key)
            lock.unlock()
            return hit
        }
        lock.unlock()
        guard let value = compute() else { return nil }
        lock.lock()
        if store[key] == nil {
            order.append(key)
        } else {
            touch(key)
        }
        store[key] = value
        while order.count > limit {
            store.removeValue(forKey: order.removeFirst())
        }
        lock.unlock()
        return value
    }

    private func touch(_ key: String) {
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
            order.append(key)
        }
    }
}
