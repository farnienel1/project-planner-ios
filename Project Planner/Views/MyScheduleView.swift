//
//  MyScheduleView.swift
//  Project Planner
//
//  Admins/Managers: book themselves into a site (project/small work) or office – AM, PM, Full Day.
//  Operatives: view their week-only schedule and "Add to Calendar".
//

import SwiftUI
import FirebaseAuth

// MARK: - Manager schedule booking helpers (fileprivate)

fileprivate struct SecondBookingDialog: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let onConfirm: () -> Void
}

fileprivate struct CustomHoursEditorContext: Identifiable {
    let id = UUID()
    let days: [Date]
    let locationType: ManagerLocationType
    let locationId: UUID?
    let customLocationName: String?
    /// When replacing an existing manager booking (edit flow).
    var replaceBookingId: UUID?
    var seedStart: String?
    var seedEnd: String?
    var seedBreakRemoved: Bool?
}

// MARK: - Hours / overtime (project_planner_hours_and_overtime_system.html)

fileprivate struct DayHoursSegmentTotals {
    /// Hours shown in the day summary: `payrollHoursResult.totalPaidHours` summed — the pay rule's hours for that day
    /// (a Saturday window counting 8h is 8h; Sunday every hour ×2 is 13h), never the clock duration.
    var totalPaidHours: Double
    var otReported: Double
    /// RULEBOOK 1.39.0: clock hours at the multiplier and the unpaid break in them (`payrollMultipliedHours`), and the
    /// rates seen, for "incl. 6h OT × 1.5 = 9h" (`overtimeIncludedText`).
    var otClockHours: Double = 0
    var otBreakHours: Double = 0
    var otMultipliers: Set<Double> = []
}

fileprivate func mergedDaySegments(
    manager: [ManagerSiteBooking],
    operative: [Booking],
    day: Date,
    policy: OrgPayrollTimePolicy
) -> DayHoursSegmentTotals {
    var totals = DayHoursSegmentTotals(totalPaidHours: 0, otReported: 0)
    func add(_ result: PayrollHoursResult, split: Double) {
        totals.totalPaidHours += result.totalPaidHours
        totals.otReported += split
        if let multiplied = result.multipliedHours, multiplied.clockHours > 0 {
            totals.otClockHours += multiplied.clockHours
            totals.otBreakHours += multiplied.breakHours
            totals.otMultipliers.insert(multiplied.multiplier)
        }
    }
    for b in manager {
        // Same figures as web and Daily Overview: `workedHoursSplit(payrollHoursResult)` (never multiplied).
        add(b.payrollHoursResult(policy: policy), split: b.workedHoursSplit(policy: policy)?.outsideWorkedHours ?? 0)
    }
    for b in operative {
        add(b.payrollHoursResult(policy: policy), split: b.workedHoursSplit(policy: policy)?.outsideWorkedHours ?? 0)
    }
    return totals
}

/// Icon tile colour family per location type (Midnight design). Display only.
fileprivate func myScheduleLocationFamily(_ t: ManagerLocationType) -> PPFamily {
    switch t {
    case .office: return .plan
    case .workingFromHome: return .people
    case .siteSurvey: return .trade
    case .project, .smallWork: return .sites
    case .custom: return .system
    }
}

/// Icon tile symbol per location type (Midnight design). Display only.
fileprivate func myScheduleLocationSymbol(_ t: ManagerLocationType) -> String {
    switch t {
    case .office: return "building.2.fill"
    case .workingFromHome: return "house.fill"
    case .siteSurvey: return "mappin.and.ellipse"
    case .project: return "hammer.fill"
    case .smallWork: return "wrench.and.screwdriver.fill"
    case .custom: return "mappin"
    }
}

/// Small amber pill (OT, Annual Leave) that reads in light and dark mode.
fileprivate struct MyScheduleAmberPill: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(PPFamily.trade.bottom)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(PPFamily.trade.top.opacity(0.16), in: Capsule())
    }
}

/// Small uppercase caption used above groups of rows on the light sheet.
fileprivate struct MyScheduleCaption: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .tracking(0.8)
            .textCase(.uppercase)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }
}

/// Rounded card surface on the light sheet (same look as the Daily overview cards).
fileprivate extension View {
    func myScheduleCard(cornerRadius: CGFloat = PPMetrics.cardRadius) -> some View {
        background(PPColor.card, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

fileprivate func managerBookingOtChipText(_ b: ManagerSiteBooking, policy: OrgPayrollTimePolicy) -> String? {
    // RULEBOOK 1.20.4 `multipliedHoursText` over `payrollMultipliedHours`: "OT 6.5h × 2 − 0.5h break = 12.5h".
    guard let multiplied = b.payrollHoursResult(policy: policy).multipliedHours, multiplied.clockHours > 0.05 else { return nil }
    return "OT \(multiplied.text)"
}

/// Clock range plus paid hours (break deducted for standard window bookings).
fileprivate func managerBookingClockSubtitle(_ b: ManagerSiteBooking, day: Date, policy: OrgPayrollTimePolicy) -> String {
    let block = b.calendarBlock(on: day, policy: policy)
    // Clock text of an organisation-zone instant (never the phone's zone, guardrail 2).
    let f = OrganizationWeekSupport.formatter("HH:mm")
    let start: String
    let end: String
    if let s = b.workStartTime, let e = b.workEndTime, !s.isEmpty, !e.isEmpty {
        start = s
        end = e
    } else {
        start = f.string(from: block.start)
        end = f.string(from: block.end)
    }
    // Hours from the pay rule for that day (`payrollHoursResult`), never the clock duration.
    return "\(start) – \(end) · \(b.payrollHoursResult(policy: policy).paidHoursLabel)"
}

fileprivate func operativeBookingOtChipText(_ b: Booking, policy: OrgPayrollTimePolicy) -> String? {
    // RULEBOOK 1.20.4 `multipliedHoursText` over `payrollMultipliedHours`: "OT 6.5h × 2 − 0.5h break = 12.5h".
    guard let multiplied = b.payrollHoursResult(policy: policy).multipliedHours, multiplied.clockHours > 0.05 else { return nil }
    return "OT \(multiplied.text)"
}

fileprivate func operativeBookingClockSubtitle(_ b: Booking, day: Date, policy: OrgPayrollTimePolicy) -> String {
    let block = b.calendarBlock(on: day, policy: policy)
    // Clock text of an organisation-zone instant (never the phone's zone, guardrail 2).
    let f = OrganizationWeekSupport.formatter("HH:mm")
    let start: String
    let end: String
    if let s = b.workStartTime, let e = b.workEndTime, !s.isEmpty, !e.isEmpty {
        start = s
        end = e
    } else {
        start = f.string(from: block.start)
        end = f.string(from: block.end)
    }
    // Hours from the pay rule for that day (`payrollHoursResult`), never the clock duration.
    return "\(start) – \(end) · \(b.payrollHoursResult(policy: policy).paidHoursLabel)"
}

/// RULEBOOK 1.39.0 §10 `myScheduleClashMarkers`: the clash marker per booking id for the viewer's own bookings, from
/// the same inputs Warnings passes (`operativeClashGroups` / `managerClashGroups`: the roster accounts with their former
/// and same-email ids, the operatives catalogue, `clashManagerIds`, the working-hours state), the live approvals
/// (`WarningResolutionStore.clashMarkerDecisions`, nil until loaded — nothing reads approved), the viewer's real warning
/// scope (`WarningScopeSupport` → `warningScopeFor`) and today's Warnings clash days (`warningScanWindow` →
/// `clashScanDays`), so "Open Warnings" is offered only for a clash Warnings lists now. Callers pass the day before
/// the shown day too: an overnight booking clashes with the next morning (review 11 Nov).
@MainActor
fileprivate func myScheduleClashMarkerMap(
    manager: [ManagerSiteBooking],
    operative: [Booking],
    userStore: UserStore,
    operativeStore: OperativeStore,
    organizationSettings: OrganizationSettings?,
    resolutionStore: WarningResolutionStore,
    fallbackPolicy: OrgPayrollTimePolicy,
    placeLabel: (Booking) -> String,
    managerPlaceLabel: (ManagerSiteBooking) -> String
) -> [String: RulebookMyScheduleClashMarker] {
    guard manager.count + operative.count >= 2 else { return [:] }
    func dayKey(_ date: Date) -> String { CanonicalBusinessEngine.dayKeyInOrganizationZone(date) ?? "" }
    let users = userStore.organizationUsers
    let viewer = userStore.currentUser
    var viewerIds: [String] = []
    if let viewer { viewerIds = [viewer.id] + viewer.formerUserIds + viewer.sameEmailUserIds }
    viewerIds += operative.map { Booking.operativeMatchKey(for: $0.operativeId) }
    var input: [String: Any] = [
        "operativeBookings": operative.map { b -> [String: Any] in
            [
                "id": b.id.uuidString,
                "operativeId": Booking.operativeMatchKey(for: b.operativeId),
                "dayKey": dayKey(b.date),
                "timeSlot": b.timeSlot.rawValue,
                "workStartTime": b.workStartTime ?? NSNull(),
                "workEndTime": b.workEndTime ?? NSNull(),
                "status": b.occupiesDay ? "Confirmed" : "Cancelled",
                "placeLabel": placeLabel(b),
                "projectId": b.projectId.uuidString,
            ]
        },
        "managerBookings": manager.map { b -> [String: Any] in
            let isJob = b.locationType == .project || b.locationType == .smallWork
            let jobId: Any = isJob ? (b.locationId.map { $0.uuidString as Any } ?? NSNull()) : NSNull()
            return [
                "id": b.id.uuidString,
                "userId": b.userId,
                "dayKey": dayKey(b.date),
                "timeSlot": b.timeSlot.rawValue,
                "workStartTime": b.workStartTime ?? NSNull(),
                "workEndTime": b.workEndTime ?? NSNull(),
                "placeLabel": managerPlaceLabel(b),
                "jobId": jobId,
            ]
        },
        "people": [
            "accounts": users.map { user -> [String: Any] in
                ["id": user.id, "email": user.email.lowercased(), "formerIds": user.formerUserIds, "aliasIds": user.sameEmailUserIds]
            },
            "operatives": operativeStore.allOperatives.map { ["id": Booking.operativeMatchKey(for: $0.id), "email": $0.email.lowercased()] },
        ],
        "managerIds": RulebookRosterLists.clashManagerIds(users.map(RulebookRosterLists.levelRow)) ?? [],
        // The viewer's real scope: nil from `WarningScopeSupport` is everything for a loaded viewer; no viewer → no button.
        "canOpenWarnings": userStore.canViewStaffWarnings() && JobAccessContext.readViewer != nil,
        "scope": WarningScopeSupport.scope(
            bookings: operative,
            managerBookings: manager,
            users: users,
            operatives: operativeStore.allOperatives
        ) ?? (["kind": "all"] as [String: Any]),
        "viewerIds": viewerIds,
        "viewerEmail": viewer?.email ?? NSNull(),
    ]
    input["day"] = CanonicalBusinessEngine.dayPolicyArgument(
        fallbackPolicy: fallbackPolicy, timeZone: OrganizationRulebookContext.timeZoneIdentifier
    ) ?? NSNull()
    input["decisions"] = resolutionStore.clashMarkerDecisions() ?? NSNull()
    if let settings = organizationSettings {
        let bookedDayKeys = Set(operative.map { dayKey($0.date) } + manager.map { dayKey($0.date) }).sorted()
        let window = CanonicalBusinessEngine.warningScanWindow(
            detection: settings.warningDetection, invoicing: settings.invoicing, bookedDayKeys: bookedDayKeys
        )
        input["scanDayKeys"] = window?.clashDayKeys ?? []
    } else {
        input["scanDayKeys"] = [] as [String]
    }
    return CanonicalBusinessEngine.myScheduleClashMarkers(input)
}

fileprivate struct MyScheduleBookingStripeRow: View {
    let family: PPFamily
    let symbol: String
    let title: String
    let subtitle: String
    let otChip: String?
    var showActions: Bool = false
    var onEdit: (() -> Void)?
    var onDelete: (() -> Void)?
    /// RULEBOOK §2: booking UUID string; shows "Pending sync" while the outbox holds a change for it.
    var pendingSyncEntityId: String? = nil
    /// RULEBOOK 1.39.0 §10: the clash marker for this booking (`myScheduleClashMarkers`), nil when it overlaps nothing.
    var clashMarker: RulebookMyScheduleClashMarker? = nil
    /// The note written for the booked person with the booking (`Booking.noteForPerson`); read only.
    var note: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 13) {
                PPIconTile(symbol: symbol, family: family, size: PPMetrics.menuIcon)
                Button {
                    onEdit?()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(subtitle)
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        if let note {
                            Text(note)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("myScheduleBookingStripe.note")
                        }
                        if let pendingSyncEntityId {
                            PendingSyncIndicator(entityId: pendingSyncEntityId)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(onEdit == nil)
                .accessibilityIdentifier("myScheduleBookingStripe.open")
                if let clashMarker {
                    MyScheduleClashMarkerButton(marker: clashMarker)
                }
                if let otChip {
                    MyScheduleAmberPill(text: otChip)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            if showActions, onEdit != nil || onDelete != nil {
                Rectangle()
                    .fill(Color(.separator))
                    .frame(height: 0.5)
                    .padding(.leading, 14 + PPMetrics.menuIcon + 13)
                    .accessibilityHidden(true)
                HStack(spacing: 16) {
                    if let onEdit {
                        Button(action: onEdit) {
                            Text("Edit")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(PPColor.brand)
                        }
                        .accessibilityIdentifier("myScheduleBookingStripe.edit")
                        .buttonStyle(.plain)
                    }
                    Spacer(minLength: 0)
                    if let onDelete {
                        Button(action: onDelete) {
                            Image(systemName: "trash")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 32, height: 32)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Delete booking")
                        .accessibilityIdentifier("myScheduleBookingStripe.delete")
                        .buttonStyle(.plain)
                    }
                }
                .padding(.leading, 14 + PPMetrics.menuIcon + 13)
                .padding(.trailing, 10)
                .padding(.vertical, 4)
            }
        }
        .myScheduleCard(cornerRadius: PPMetrics.rowCardRadius)
    }
}

fileprivate struct MyScheduleDayNavigatorCard: View {
    let day: Date
    let onPrev: () -> Void
    let onNext: () -> Void
    let onSelectDay: () -> Void
    /// Schedule days are organisation business days (§1).
    private var cal: Calendar { OrganizationRulebookContext.calendar }

    /// Sits on the navy header (Daily overview style): round ‹ › buttons either side of a big date.
    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Button(action: onPrev) {
                Image(systemName: "chevron.left")
            }
            .accessibilityLabel("Previous day")
            .accessibilityIdentifier("myScheduleDayNavigatorCard.back")
            .buttonStyle(PPOnNavyCircleButtonStyle())
            Button(action: onSelectDay) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(cal.isDate(day, inSameDayAs: Date()) ? "Today · Tap to pick a day" : "Tap to pick a day")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(PPColor.onNavySecondary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(dayTitle)
                            .font(.system(.title2, design: .rounded))
                            .fontWeight(.bold)
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                        Image(systemName: "calendar")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(PPColor.onNavySecondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("myScheduleDayNavigatorCard.todayTapToPickADay")
            .buttonStyle(PPPressableButtonStyle())
            Button(action: onNext) {
                Image(systemName: "chevron.right")
            }
            .accessibilityLabel("Next day")
            .accessibilityIdentifier("myScheduleDayNavigatorCard.chevronRight")
            .buttonStyle(PPOnNavyCircleButtonStyle())
        }
    }

    private var dayTitle: String {
        let f = DateFormatter()
        f.calendar = cal
        f.timeZone = cal.timeZone
        f.dateFormat = "EEEE, d MMM"
        return f.string(from: day)
    }
}

fileprivate struct MyScheduleTodaysHoursCard: View {
    let day: Date
    let policy: OrgPayrollTimePolicy
    let segments: DayHoursSegmentTotals
    let workIntervals: [ScheduleWorkInterval]
    var annualLeaveLabel: String? = nil
    var annualLeaveTimeSlot: HolidayTimeSlot? = nil

    private var timeline: PayrollTimePolicyCatalog.DayTimelinePolicy {
        PayrollTimePolicyCatalog.timelinePolicy(for: day, policy: policy)
    }

    private static let leaveGradient = LinearGradient(
        colors: [Color(red: 0.60, green: 0.24, blue: 0.11), Color(red: 0.78, green: 0.40, blue: 0.27)],
        startPoint: .leading,
        endPoint: .trailing
    )

    private var hourTicks: some View {
        HStack {
            ForEach(["6:00", "9:00", "12:00", "15:00", "18:00"], id: \.self) { t in
                Text(t)
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
            }
        }
    }

    /// RULEBOOK 1.39.0 `overtimeIncludedText`: "incl. 6h OT × 1.5 = 9h"; several rates keep the clock hours only.
    private static func overtimeIncludedLine(_ segments: DayHoursSegmentTotals) -> String? {
        guard segments.otClockHours > 0.05 else { return nil }
        if segments.otMultipliers.count == 1, let rate = segments.otMultipliers.first {
            return CanonicalBusinessEngine.overtimeIncludedText(
                clockHours: segments.otClockHours, multiplier: rate, breakHours: segments.otBreakHours
            )
        }
        return "incl. \(ScheduleCoverageFormat.hours(segments.otClockHours))h OT"
    }

    @ViewBuilder
    var body: some View {
        if let annualLeaveLabel, !annualLeaveLabel.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 13) {
                    PPIconTile(symbol: "sun.max.fill", family: .trade, size: PPMetrics.menuIcon)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Total hours")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text("Standard \(timeline.standardWindowStart ?? policy.standardDayStart)–\(timeline.standardWindowEnd ?? policy.standardDayEnd)")
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    MyScheduleAmberPill(text: "Annual Leave")
                }
                GeometryReader { geo in
                    let w = geo.size.width
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(PPColor.well)
                        switch annualLeaveTimeSlot ?? .fullDay {
                        case .fullDay:
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Self.leaveGradient)
                                .frame(width: w)
                        case .morning:
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Self.leaveGradient)
                                .frame(width: w * 0.5)
                        case .afternoon:
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Self.leaveGradient)
                                .frame(width: w * 0.5)
                                .offset(x: w * 0.5)
                        }
                    }
                    .overlay(alignment: .center) {
                        Text(annualLeaveLabel)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                }
                .frame(height: 28)
                hourTicks
            }
            .padding(14)
            .myScheduleCard()
        } else {
            let ot = segments.otReported
            let paidSum = segments.totalPaidHours
            // Review of #235: "paid day unavailable" when the rulebook did not answer, never "0 hrs".
            let paidStdText = CanonicalBusinessEngine.weekdayPaidHours(policy).map { ScheduleCoverageFormat.hours($0) + " hrs" } ?? "paid day unavailable"
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 13) {
                    PPIconTile(symbol: "clock.fill", family: .plan, size: PPMetrics.menuIcon)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Total hours")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text("Standard \(timeline.standardWindowStart ?? policy.standardDayStart)–\(timeline.standardWindowEnd ?? policy.standardDayEnd) · \(paidStdText)")
                            .font(.footnote)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 3) {
                            Text(ScheduleCoverageFormat.hours(paidSum))
                                .font(.system(.title2, design: .rounded))
                                .fontWeight(.bold)
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                            Text("hrs")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        // RULEBOOK 1.39.0 `overtimeIncludedText`: the overtime is part of the total — "incl. 6h OT ×
                        // 1.5 = 9h" (never "+6 overtime"); several rates keep the clock hours only.
                        if ot > 0.05, let included = Self.overtimeIncludedLine(segments) {
                            Text(included)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(PPFamily.trade.bottom)
                        }
                    }
                }
                ScheduleHoursTimelineBar(
                    day: day,
                    policy: policy,
                    workIntervals: workIntervals,
                    centerLabel: paidSum > 0.05 ? "\(ScheduleCoverageFormat.hours(paidSum))h" : nil
                )
                hourTicks
                // RULEBOOK 1.19.0: that day's unpaid break (`unpaidBreakAppliesOnDay`, `payrollBreakOnDay`) — weekdays and a
                // weekend day whose own break is unpaid.
                if workIntervals.contains(where: { !$0.breakRemoved }),
                   CanonicalBusinessEngine.unpaidBreakAppliesOnDay(policy: policy, dayKey: CanonicalBusinessEngine.bookingDayKey(day)),
                   let dayBreak = CanonicalBusinessEngine.payrollBreakOnDay(policy: policy, dayKey: CanonicalBusinessEngine.bookingDayKey(day)) {
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color(red: 0.98, green: 0.65, blue: 0.15))
                            .frame(width: 14, height: 4)
                        Text("\(dayBreak.minutes)-minute unpaid break (\(ManagerScheduleInterval.formatMinutes(dayBreak.start))–\(ManagerScheduleInterval.formatMinutes(dayBreak.end)))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(14)
            .myScheduleCard()
        }
    }
}

fileprivate struct ManagerCustomHoursSheet: View {
    let context: CustomHoursEditorContext
    let policy: OrgPayrollTimePolicy
    /// Start, end, break removed, and the overtime rate on screen (nil = the organisation's, RULEBOOK 1.32.0 §25).
    let onSave: (String, String, Bool, Double?) -> Void
    let onCancel: () -> Void

    @State private var startText: String
    @State private var endText: String
    @State private var breakRemoved = false
    /// RULEBOOK 1.32.0 §25 (decision A): pre-filled with the organisation's rate (nil); stored per day only when changed.
    @State private var overtimeRate: Double?
    @State private var errorMessage: String?
    /// `customHoursBreakWarning` (RULEBOOK 1.13.0 §8): the confirm step before saving hours over the unpaid break.
    @State private var breakWarningMessage: String?
    /// Worked out when the times, break or rate change, never per redraw.
    /// RULEBOOK 1.62.0 §4.3 `bookingHoursBreakdownDays`: "How the hours add up" (Normal / Overtime / Total paid hours).
    @State private var hoursBreakdown: RulebookHoursBreakdown?
    /// RULEBOOK 1.19.0 `unpaidBreakAppliesOnDay`: the "No break" toggle only when a booked day takes an unpaid break off.
    private let breakApplies: Bool

    init(context: CustomHoursEditorContext, policy: OrgPayrollTimePolicy, onSave: @escaping (String, String, Bool, Double?) -> Void, onCancel: @escaping () -> Void) {
        self.context = context
        self.policy = policy
        self.breakApplies = context.days.isEmpty
            ? !policy.breakPaid
            : context.days.contains { day in
                CanonicalBusinessEngine.unpaidBreakAppliesOnDay(
                    policy: CanonicalBusinessEngine.payrollPolicyInEffect(on: day, fallback: policy),
                    dayKey: CanonicalBusinessEngine.bookingDayKey(day)
                )
            }
        self.onSave = onSave
        self.onCancel = onCancel
        let seedS = context.seedStart?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let seedE = context.seedEnd?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // RULEBOOK 1.13.1 `weekendCustomHoursDefault`: a set-window weekend day opens on that day's window. One pair of
        // times for the whole request opens on the first selected Saturday's (1.17.0, web `customHoursPrefillForDates`).
        // RULEBOOK 1.18.0 `customHoursPrefillForDays`: the pair for the whole selection, each day under its own rules.
        let prefillDay = CanonicalBusinessEngine.singlePairPrefillDay(context.days) ?? Date()
        let dayPrefill = CanonicalBusinessEngine.customHoursPrefill(on: prefillDay, policy: policy)
        let selection = CanonicalBusinessEngine.customHoursPrefill(on: context.days, fallbackPolicy: policy)
            .flatMap { $0.kind == .mixed ? nil : $0 }
        let prefill = (start: selection?.start ?? dayPrefill.start, end: selection?.end ?? dayPrefill.end)
        _startText = State(initialValue: seedS.isEmpty ? prefill.start : seedS)
        _endText = State(initialValue: seedE.isEmpty ? prefill.end : seedE)
        _breakRemoved = State(initialValue: context.seedBreakRemoved ?? false)
    }

    var body: some View {
        NavigationView {
            Form {
                Section {
                    TextField("Start (HH:mm)", text: $startText)
                        .accessibilityIdentifier("managerCustomHours.startHHMm")
                        .keyboardType(.numbersAndPunctuation)
                    TextField("End (HH:mm)", text: $endText)
                        .accessibilityIdentifier("managerCustomHours.endHHMm")
                        .keyboardType(.numbersAndPunctuation)
                    if breakApplies {
                        Toggle("No break (on this booking)", isOn: $breakRemoved)
                            .accessibilityIdentifier("managerCustomHours.noBreakOnThisBooking")
                    }
                    if !context.days.isEmpty {
                        WeekendBookingNoteView(days: context.days, policy: policy)
                    }
                    if let hoursBreakdown {
                        HoursBreakdownCardView(breakdown: hoursBreakdown)
                    }
                    // RULEBOOK 1.32.0 §25: pre-filled with the first booked day's organisation rate
                    // (`overtimeRateCreateControl`); each day is stored against its own rate on save.
                    BookingCreateOvertimeRateField(day: context.days.first ?? Date(), rate: $overtimeRate)
                } footer: {
                    Text("Uses your organisation standard day (\(policy.standardDayStart)–\(policy.standardDayEnd)) as the default. Touching times (e.g. one job ends when the next starts) are allowed.")
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Custom hours")
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: "\(startText)|\(endText)|\(breakRemoved)|\(overtimeRate.map { String($0) } ?? "org")", initial: true) { _, _ in
                let start = startText.trimmingCharacters(in: .whitespacesAndNewlines)
                let end = endText.trimmingCharacters(in: .whitespacesAndNewlines)
                // RULEBOOK 1.43.0 §25: priced at the rate on screen (nil = the organisation's).
                // RULEBOOK 1.62.0: one card per group of days that read the same.
                hoursBreakdown = CanonicalBusinessEngine.hoursBreakdown(
                    on: context.days,
                    start: start,
                    end: end,
                    isBreakRemoved: breakRemoved,
                    fallbackPolicy: policy,
                    otMultiplierOverride: overtimeRate
                )
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onCancel() }
                        .accessibilityIdentifier("managerCustomHours.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { validateAndSave() }
                        .accessibilityIdentifier("managerCustomHours.save")
                }
            }
            .alert("Unpaid break", isPresented: Binding(
                get: { breakWarningMessage != nil },
                set: { if !$0 { breakWarningMessage = nil } }
            )) {
                Button("Go back", role: .cancel) { breakWarningMessage = nil }
                    .accessibilityIdentifier("managerCustomHours.breakWarning.back")
                Button("Save anyway") {
                    breakWarningMessage = nil
                    validateAndSave(breakWarningConfirmed: true)
                }
                    .accessibilityIdentifier("managerCustomHours.breakWarning.save")
            } message: {
                Text(breakWarningMessage ?? "")
            }
        }
    }

    private func validateAndSave(breakWarningConfirmed: Bool = false) {
        errorMessage = nil
        let s = startText.trimmingCharacters(in: .whitespacesAndNewlines)
        let e = endText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let sm = ManagerScheduleInterval.parseMinutes(s),
              let em = ManagerScheduleInterval.parseMinutes(e),
              em > sm else {
            errorMessage = "Enter valid times (HH:mm) with end after start."
            return
        }
        // RULEBOOK 1.13.0 §8 `customHoursBreakWarning`, on any of the days being booked.
        if !breakWarningConfirmed,
           let warning = context.days.lazy.compactMap({ day in
               CanonicalBusinessEngine.customHoursBreakWarning(
                   on: day, policy: policy, workStartTime: s, workEndTime: e, isBreakRemoved: breakRemoved
               )
           }).first {
            breakWarningMessage = warning
            Feedback.play(.warningShown)
            return
        }
        onSave(s, e, breakRemoved, overtimeRate)
    }
}

struct MyScheduleView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var holidayStore: HolidayStore
    @EnvironmentObject private var smartCache: SmartCacheService

    private var isOperativeMode: Bool { userStore.isOperativeMode() }
    /// Office / site attendance booking is only for organisation admins and managers — not operatives. RULEBOOK §2
    /// `canScheduleOperatives` through `CanonicalBusinessEngine` (`UserStore.canOpenJobScheduling`; owner 23 Nov gap 3):
    /// a manager with no level flag (manager level, §11 1.23.1) gets it too; no own role check here.
    private var canBookManagerSiteAttendance: Bool {
        if isOperativeMode { return false }
        return userStore.canOpenJobScheduling()
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
            if !smartCache.isOnline {
                // RULEBOOK §2: My Schedule is read-only offline data, labelled "Last updated".
                LastUpdatedOfflineLabel()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, PPMetrics.screenGutter)
                    .padding(.vertical, 6)
            }
            Group {
                if isOperativeMode {
                    OperativeScheduleContentView()
                        .environmentObject(bookingStore)
                        .environmentObject(projectStore)
                        .environmentObject(operativeStore)
                        .environmentObject(userStore)
                        .environmentObject(holidayStore)
                        .environmentObject(managerScheduleStore)
                        .environmentObject(firebaseBackend)
                } else if canBookManagerSiteAttendance {
                    ManagerScheduleContentView()
                        .environmentObject(firebaseBackend)
                        .environmentObject(managerScheduleStore)
                        .environmentObject(projectStore)
                        .environmentObject(bookingStore)
                        .environmentObject(operativeStore)
                        .environmentObject(userStore)
                        .environmentObject(holidayStore)
                } else {
                    VStack(spacing: 16) {
                        PPIconTile(symbol: "lock.fill", family: .system, size: PPMetrics.quickActionIcon, lifted: true)
                        Text("Office and site attendance booking is only available to administrators and managers.")
                            .font(.body)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal)
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity)
                    .myScheduleCard()
                    .padding(.horizontal, PPMetrics.screenGutter)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("My Schedule")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                        .accessibilityIdentifier("mySchedule.done")
                        .fontWeight(.semibold)
                        .tint(.white)
                }
            }
            .ppNavyNavigationBar()
        }
        .onAppear {
            managerScheduleStore.loadData()
        }
    }
}

// MARK: - Manager / Admin: book into site or office (AM, PM, Full Day)

struct ManagerScheduleContentView: View {
    /// RULEBOOK 1.39.0 §10 (review): the clash markers redraw when an approval, dismissal or accepted clash changes.
    @ObservedObject private var resolutionStore = WarningResolutionStore.shared
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var holidayStore: HolidayStore
    @EnvironmentObject var appSettings: AppSettingsStore
    @EnvironmentObject var notificationService: NotificationService

    /// Schedule days are organisation business days (§1).
    private var calendar: Calendar { OrganizationRulebookContext.calendar }
    @State private var weekStart: Date = Date()
    @State private var selectedDate: Date?
    /// Expanded "Book yourself in" item: true = Office, non-nil UUID = that project/small work (only one expanded at a time).
    @State private var expandedStandardLocation: ManagerLocationType?
    @State private var expandedLocationId: UUID?
    @State private var isMultiDaySelectionEnabled = false
    @State private var selectedDates: Set<Date> = []
    @State private var expandedCustomLocationName: String?
    @State private var customHoursContext: CustomHoursEditorContext?
    @State private var managerBookingEditTarget: ManagerSiteBooking?
    @State private var operativeBookingEditTarget: Booking?
    /// Why a labour booking delete did not happen (refused or offline), shown once the edit sheet has closed.
    @State private var labourDeleteRefusalMessage: String?
    /// Why an Edit booking save did not happen, shown once the sheet has closed.
    @State private var bookingEditRefusalMessage: String?
    /// True while this screen presents something the "Booking not saved" alert cannot go on top of.
    private var bookingRefusalCovered: Bool {
        managerBookingEditTarget != nil
            || operativeBookingEditTarget != nil
            || leaveGate.pending != nil
            || customHoursContext != nil
            || addBookingDay != nil
            || showingCalendarDestinationPicker
            || showingDayPicker
            || labourDeleteRefusalMessage != nil
            || secondBookingDialog != nil
            || addToCalendarMessage != nil
            || weekendMixMessage != nil
    }
    @EnvironmentObject private var smartCache: SmartCacheService

    /// Delete on a labour booking only when the rulebook allows it (`canDeleteBooking` via
    /// `BookingStore.canDeleteBooking`: admins on any job, managers on jobs they manage, never operatives). A refused
    /// delete is reported, not hidden.
    private func labourBookingDeleteAction(_ booking: Booking) -> (() -> Void)? {
        guard bookingStore.canDeleteBooking(booking) else { return nil }
        return {
            operativeBookingEditTarget = nil
            Task {
                if let message = await bookingStore.deleteBookingReportingRefusal(booking) {
                    labourDeleteRefusalMessage = message
                }
                Feedback.play(bookingStore.deleteOutcome(of: booking), success: .bookingDeleted)
            }
        }
    }
    /// RULEBOOK 1.16.0 `bookingLeaveConflicts`: annual leave on the booked days is ticked or dropped first.
    @StateObject private var leaveGate = BookingConflictGate()
    @State private var secondBookingDialog: SecondBookingDialog?
    @State private var isBookYourselfExpanded = false
    @State private var isProjectsExpanded = false
    @State private var isSmallWorksExpanded = false
    @State private var searchText = ""
    @State private var expandedSearchItemId: String?
    /// "+ Add booking" is open for this day. It keeps the day it was opened for when the page moves on at midnight
    /// (`OrganizationDayWatch`).
    @State private var addBookingDay: AddBookingDay?
    @State private var addToCalendarMessage: String?
    /// `WEEKEND_WEEKDAY_MIX_MESSAGE` when a multi-day pick would mix weekdays and weekend days (RULEBOOK 1.13.1).
    @State private var weekendMixMessage: String?
    @State private var showingCalendarDestinationPicker = false
    @State private var showingDayPicker = false

    private struct LocationSearchItem: Identifiable {
        let id: String
        let title: String
        let locationType: ManagerLocationType
        let locationId: UUID?
        let customLocationName: String?
    }

    /// RULEBOOK §1 `organizationWeekDayKeys`: organisation-zone midnight of each day of the organisation week,
    /// Monday to Sunday (never the phone's calendar, guardrail 2).
    private var weekDates: [Date] {
        OrganizationWeekSupport.weekDays(containing: weekStart)
    }

    private var liveProjects: [Project] {
        // RULEBOOK 1.21.1 §21 `bookableJobs` for a manager site booking: visible, not inactive and writable; the
        // job's dates are never checked (a job past its end date stays bookable).
        WorkAccess.bookableWorks(
            from: projectStore.projects + projectStore.smallWorks,
            catalogue: .projects,
            userStore: userStore,
            operativeStore: operativeStore,
            bookingStore: bookingStore,
            managerBookings: managerScheduleStore.managerSiteBookings,
            taskStore: nil,
            bookingCollection: "managerSiteBookings"
        )
    }

    private var liveSmallWorks: [Project] {
        // RULEBOOK 1.21.1 §21 `bookableJobs` for a manager site booking: visible, not inactive and writable; the
        // job's dates are never checked (a job past its end date stays bookable).
        WorkAccess.bookableWorks(
            from: projectStore.projects + projectStore.smallWorks,
            catalogue: .smallWorks,
            userStore: userStore,
            operativeStore: operativeStore,
            bookingStore: bookingStore,
            managerBookings: managerScheduleStore.managerSiteBookings,
            taskStore: nil,
            bookingCollection: "managerSiteBookings"
        )
    }

    /// RULEBOOK 1.32.0 §2 `canBookOtherLocationsFor(viewer, [me])`: whether Office / Working from home / Site survey /
    /// the custom items are offered on My Schedule (a manager or an admin for themself; operatives never).
    /// The person is the viewer's own users id (the id the viewer's `ids` are built from), as web passes `user.id`.
    private var mayBookOtherLocations: Bool {
        guard let me = (userStore.displayUser ?? userStore.currentUser)?.id else { return false }
        return CanonicalBusinessEngine.canBookOtherLocationsFor(userStore.displayJobAccessViewer, personUserIds: [me])
    }

    private var myManagerId: UUID? {
        guard let email = userStore.currentUser?.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return operativeStore.allManagers.first {
            $0.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == email
        }?.id
    }

    private var myManagedProjects: [Project] {
        guard let managerId = myManagerId else { return [] }
        return liveProjects
            .filter { $0.managerId == managerId }
            .sorted { lhs, rhs in
                if lhs.jobNumber != rhs.jobNumber { return lhs.jobNumber < rhs.jobNumber }
                return lhs.siteName.localizedCaseInsensitiveCompare(rhs.siteName) == .orderedAscending
            }
    }

    private var myManagedSmallWorks: [Project] {
        guard let managerId = myManagerId else { return [] }
        return liveSmallWorks
            .filter { $0.managerId == managerId }
            .sorted { lhs, rhs in
                if lhs.jobNumber != rhs.jobNumber { return lhs.jobNumber < rhs.jobNumber }
                return lhs.siteName.localizedCaseInsensitiveCompare(rhs.siteName) == .orderedAscending
            }
    }

    private var searchableLocationItems: [LocationSearchItem] {
        var out: [LocationSearchItem] = []
        // Exactly `enabledScheduleLocations(options)` (rulebook), same rows as Book labour → Other, and only when
        // `canBookOtherLocationsFor` lets the viewer book themself there (RULEBOOK 1.32.0 §2).
        for pick in appSettings.settings.myScheduleOptions.enabledScheduleLocationPicks() where mayBookOtherLocations {
            out.append(LocationSearchItem(
                id: "std:\(pick.id.lowercased())",
                title: pick.title,
                locationType: pick.managerLocationType,
                locationId: nil,
                customLocationName: pick.customLocationName
            ))
        }
        for p in liveProjects {
            out.append(LocationSearchItem(
                id: "project:\(p.id.uuidString)",
                title: "\(p.jobNumber) \(p.siteName)",
                locationType: .project,
                locationId: p.id,
                customLocationName: nil
            ))
        }
        for p in liveSmallWorks {
            out.append(LocationSearchItem(
                id: "small:\(p.id.uuidString)",
                title: "\(p.jobNumber) \(p.siteName)",
                locationType: .smallWork,
                locationId: p.id,
                customLocationName: nil
            ))
        }
        return out
    }

    private var filteredSearchItems: [LocationSearchItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return [] }
        return searchableLocationItems.filter {
            $0.title.localizedCaseInsensitiveContains(q)
        }
    }

    /// RULEBOOK 1.20.0 §9 (web `myScheduleAnnualLeaveLabel`): "Full Day", or a half with its clock range from
    /// `leaveHalfDayWindows` (the exact middle of the working day in effect that day), e.g. "AM (06:30–10:30)".
    static func leaveSlotText(_ timeSlot: HolidayTimeSlot, policy: OrgPayrollTimePolicy) -> String {
        let half: String
        switch timeSlot {
        case .fullDay: return "Full Day"
        case .morning: half = "AM"
        case .afternoon: half = "PM"
        }
        guard let range = CanonicalBusinessEngine.leaveSlotClockRange(timeSlot: half, policy: policy) else { return half }
        return "\(half) (\(range))"
    }

    private func payrollPolicy(for day: Date) -> OrgPayrollTimePolicy {
        firebaseBackend.payrollPolicy(for: day)
    }

    /// Some admins/managers also have an operative profile and can be booked onto projects/small works.
    private func myOperativeBookings(on day: Date) -> [Booking] {
        guard let user = userStore.currentUser else { return [] }
        let ids = WorkAccess.signedInOperativeIds(
            email: user.email,
            firstName: user.firstName,
            surname: user.surname,
            operatives: operativeStore.allOperatives,
            users: userStore.organizationUsers + [user]
        )
        guard !ids.isEmpty else { return [] }
        return bookingStore.bookings.filter {
            ids.contains($0.operativeId) &&
            $0.occupiesDay &&
            calendar.isDate($0.date, inSameDayAs: day)
        }
    }

    private func operativeBookingTitle(_ booking: Booking) -> String {
        let job = projectStore.projects.first(where: { $0.id == booking.projectId }) ??
            projectStore.smallWorks.first(where: { $0.id == booking.projectId })
        return job.map { "\($0.jobNumber) \($0.siteName)" } ?? "Project booking"
    }

    private var signedInAccountIds: Set<String> {
        WorkAccess.signedInAccountIds(
            authUid: firebaseBackend.currentUser?.uid,
            currentUser: userStore.displayUser ?? userStore.currentUser,
            organizationUsers: userStore.organizationUsers
        )
    }

    private func mySiteBookings(on date: Date) -> [ManagerSiteBooking] {
        managerScheduleStore.myBookings(on: date, matching: signedInAccountIds)
    }

    private func hasScheduleDot(on date: Date) -> Bool {
        !mySiteBookings(on: date).isEmpty || !myOperativeBookings(on: date).isEmpty
    }

    /// This account's leave (approved and pending) whose leave days (`leaveRecordDayKeys`) include `day`.
    /// Matched by account: every id the account has had, or its email (§10), never by name.
    private func myHolidayBookings(on day: Date) -> [HolidayBooking] {
        guard firebaseBackend.currentUser?.uid != nil else { return [] }
        let dayKey = OrganizationRulebookContext.dayKey(day)
        // RULEBOOK 1.9.0 §10: every id of the account (`leaveRecordsForAccount`), never by name.
        let mine = holidayStore.myBookings(
            account: userStore.displayUser ?? userStore.currentUser,
            operatives: operativeStore.allOperatives
        )
        var seen = Set<UUID>()
        return mine
            .filter { seen.insert($0.id).inserted }
            .filter { $0.status != .rejected }
            .filter { LeaveRecordDays.covers($0, dayKey: dayKey) }
            .sorted { $0.startDate < $1.startDate }
    }

    /// Approved leave first; pending leave is labelled as pending (§10).
    private func annualLeaveDisplayLabel(on day: Date) -> String? {
        let bookings = myHolidayBookings(on: day)
        guard let holiday = bookings.first(where: { $0.status == .approved }) ?? bookings.first else { return nil }
        let slot = Self.leaveSlotText(holiday.timeSlot, policy: payrollPolicy(for: day))
        return holiday.status == .pending ? "Pending Annual Leave - \(slot)" : "Annual Leave - \(slot)"
    }

    private func annualLeaveTimeSlot(on day: Date) -> HolidayTimeSlot? {
        myHolidayBookings(on: day).first?.timeSlot
    }

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                if let day = selectedDate {
                    dayContent(for: day)
                }
            }
        }
        .onAppear {
            weekStart = Date()
            selectedDate = calendar.startOfDay(for: Date())
            managerScheduleStore.loadData()
        }
        .onOrganizationDayChange { previousDayKey in
            // Only when the person was looking at today; a day they chose stays.
            guard let shown = selectedDate, OrganizationRulebookContext.dayKey(shown) == previousDayKey else { return }
            weekStart = Date()
            selectedDate = OrganizationDayWatch.shownDay(shown, whenTodayWas: previousDayKey)
        }
        .onReceive(NotificationCenter.default.publisher(for: .bookingStoreDidChange)) { _ in
            // Operative project bookings refresh via @Published bookingStore; reload manager rows too.
            managerScheduleStore.loadData(force: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("managerScheduleDidChange"))) { _ in
            managerScheduleStore.loadData(force: true)
        }
        .sheet(item: $customHoursContext) { ctx in
            // The rules in effect on the day the one pair of times opens on (`singlePairPrefillDay`).
            let policyDay = CanonicalBusinessEngine.singlePairPrefillDay(ctx.days) ?? selectedDate ?? Date()
            ManagerCustomHoursSheet(
                context: ctx,
                policy: payrollPolicy(for: policyDay),
                onSave: { start, end, breakRemoved, overtimeRate in
                    let captured = ctx
                    customHoursContext = nil
                    let daysToBook = captured.days.map { calendar.startOfDay(for: $0) }.sorted()
                    runBookingFlow(
                        days: daysToBook,
                        timeSlot: .customHours,
                        workStart: start,
                        workEnd: end,
                        breakRemoved: breakRemoved,
                        locationType: captured.locationType,
                        locationId: captured.locationId,
                        customLocationName: captured.customLocationName,
                        replaceBookingId: captured.replaceBookingId,
                        overtimeRate: overtimeRate
                    )
                },
                onCancel: { customHoursContext = nil }
            )
        }
        .sheet(item: $addBookingDay) { opened in
            let bookingDay = opened.date
            ManagerSelfBookingLocationPickerSheet(
                day: bookingDay,
                policy: payrollPolicy(for: bookingDay),
                // RULEBOOK 1.32.0 §2 `canBookOtherLocationsFor`: the places that are not jobs only when the rule allows.
                companyCustomLocations: mayBookOtherLocations ? appSettings.settings.myScheduleOptions.customItems.filter {
                    appSettings.settings.myScheduleOptions.customItemEnabled[$0] ?? true
                } : [],
                showOffice: mayBookOtherLocations && appSettings.settings.myScheduleOptions.showOffice,
                showWorkingFromHome: mayBookOtherLocations && appSettings.settings.myScheduleOptions.showWorkingFromHome,
                showSiteSurvey: mayBookOtherLocations && appSettings.settings.myScheduleOptions.showSiteSurvey,
                projects: liveProjects,
                smallWorks: liveSmallWorks,
                myManagedProjects: myManagedProjects,
                myManagedSmallWorks: myManagedSmallWorks,
                onBook: { locationType, locationId, customName, slot, customStart, customEnd, overtimeRate in
                    addBookingDay = nil
                    let daysToBook: [Date] = {
                        if isMultiDaySelectionEnabled, !selectedDates.isEmpty {
                            return selectedDates.map { calendar.startOfDay(for: $0) }.sorted()
                        }
                        return [calendar.startOfDay(for: bookingDay)]
                    }()
                    runBookingFlow(
                        days: daysToBook,
                        timeSlot: slot,
                        workStart: customStart,
                        workEnd: customEnd,
                        breakRemoved: false,
                        locationType: locationType,
                        locationId: locationId,
                        customLocationName: customName,
                        overtimeRate: overtimeRate
                    )
                }
            )
        }
        .bookingConflictSheet(leaveGate)
        .sheet(item: $managerBookingEditTarget) { booking in
            let personName = managerBookingPersonName(booking)
            let policy = payrollPolicy(for: booking.date)
            let opened = ScheduleBookingEditSave.openedTimes(
                storedTimeSlot: ScheduleBookingEditSave.labourTimeSlot(booking.timeSlot).rawValue,
                policy: policy,
                referenceDay: booking.date,
                initialChoice: booking.hoursEditChoice(policy: policy)
            )
            OperativeCustomHoursSheet(
                policy: policy,
                referenceDay: booking.date,
                title: "Edit booking",
                subtitle: myScheduleEditSubtitle(date: booking.date, locationTitle: locationNameString(for: booking)),
                headerName: personName,
                headerInitials: PlannerUIInitials.from(personName),
                allowsOtMultiplierOverride: false,
                initialChoice: booking.hoursEditChoice(policy: policy),
                onSave: { start, end, breakRemoved, _ in
                    managerBookingEditTarget = nil
                    saveManagerBookingEdit(booking, start: start, end: end, breakRemoved: breakRemoved, openedTimes: opened)
                },
                onCancel: { managerBookingEditTarget = nil },
                // RULEBOOK 1.33.0 §2 `bookingRemoveAction`: Delete only for the people who may delete it.
                onDelete: managerScheduleStore.canDeleteBooking(booking) ? {
                    managerBookingEditTarget = nil
                    Task {
                        await managerScheduleStore.deleteBooking(booking)
                        Feedback.play(managerScheduleStore.deleteOutcome(of: booking), success: .bookingDeleted)
                    }
                } : nil
            )
            // Point 56: the slot buttons of Daily Overview and Scheduling (`slotOffered` on the booking day).
            .withSlotChoice(stored: ScheduleBookingEditSave.labourTimeSlot(booking.timeSlot)) { slot, breakRemoved, _ in
                managerBookingEditTarget = nil
                saveManagerBookingEdit(
                    booking,
                    start: booking.workStartTime ?? "",
                    end: booking.workEndTime ?? "",
                    breakRemoved: breakRemoved,
                    namedSlot: slot
                )
            }
        }
        .sheet(item: $operativeBookingEditTarget) { booking in
            let p = projectStore.projects.first(where: { $0.id == booking.projectId }) ??
                projectStore.smallWorks.first(where: { $0.id == booking.projectId })
            // A booking saved under a users id (no Operatives-list row, web Book labour #262) shows that account's name.
            let personName = operativeStore.allOperatives.first { $0.id == booking.operativeId }?.name
                ?? AccountLabourBooking.account(forOperativeId: booking.operativeId, users: userStore.organizationUsers)?.fullName
                ?? "Booking"
            let opened = ScheduleBookingEditSave.openedTimes(
                storedTimeSlot: booking.timeSlot.rawValue,
                policy: firebaseBackend.payrollPolicy(for: booking.date),
                referenceDay: booking.date,
                initialChoice: OperativeDayBookingChoice(from: booking)
            )
            OperativeCustomHoursSheet(
                policy: firebaseBackend.payrollPolicy(for: booking.date),
                referenceDay: booking.date,
                title: "Edit booking",
                subtitle: p.map { "\($0.jobNumber) \($0.siteName)" } ?? "Project booking",
                headerName: personName,
                headerInitials: PlannerUIInitials.from(personName),
                allowsOtMultiplierOverride: true,
                initialChoice: OperativeDayBookingChoice(from: booking),
                onSave: { start, end, isBreakRemoved, otMult in
                    operativeBookingEditTarget = nil
                    saveLabourBookingEdit(
                        booking,
                        personName: personName,
                        start: start,
                        end: end,
                        breakRemoved: isBreakRemoved,
                        otMultiplierOverride: otMult,
                        openedTimes: opened
                    )
                },
                onCancel: { operativeBookingEditTarget = nil },
                onDelete: labourBookingDeleteAction(booking),
                deleteDisabledReason: OfflinePolicy.isEnabled(.deleteBooking, isOnline: smartCache.isOnline)
                    ? nil : OfflinePolicy.onlineOnlyMessage
            )
            .withSlotChoice(stored: booking.timeSlot) { slot, isBreakRemoved, otMult in
                operativeBookingEditTarget = nil
                saveLabourBookingEdit(
                    booking,
                    personName: personName,
                    start: booking.workStartTime ?? "",
                    end: booking.workEndTime ?? "",
                    breakRemoved: isBreakRemoved,
                    otMultiplierOverride: otMult,
                    namedSlot: slot
                )
            }
        }
        .alert(
            "Booking not deleted",
            isPresented: Binding(
                get: { labourDeleteRefusalMessage != nil },
                set: { if !$0 { labourDeleteRefusalMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) { labourDeleteRefusalMessage = nil }
                .accessibilityIdentifier("mySchedule.deleteRefused.ok")
        } message: {
            Text(labourDeleteRefusalMessage ?? "")
        }
        .bookingNotSavedAlert($bookingEditRefusalMessage, screenCovered: bookingRefusalCovered)
        .confirmationDialog(
            secondBookingDialog?.title ?? "",
            isPresented: Binding(
                get: { secondBookingDialog != nil },
                set: { if !$0 { secondBookingDialog = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Add booking") {
                let run = secondBookingDialog?.onConfirm
                secondBookingDialog = nil
                run?()
            }
                .accessibilityIdentifier("managerScheduleContent.addBooking")
            Button("Cancel", role: .cancel) {
                secondBookingDialog = nil
            }
                .accessibilityIdentifier("managerScheduleContent.cancel")
        } message: {
            if let m = secondBookingDialog?.message {
                Text(m)
            }
        }
        .alert("Calendar", isPresented: .constant(addToCalendarMessage != nil)) {
            Button("OK") { addToCalendarMessage = nil }
                .accessibilityIdentifier("managerScheduleContent.ok")
        } message: {
            if let msg = addToCalendarMessage { Text(msg) }
        }
        .alert("Choose days", isPresented: Binding(
            get: { weekendMixMessage != nil },
            set: { if !$0 { weekendMixMessage = nil } }
        )) {
            Button("OK") { weekendMixMessage = nil }
                .accessibilityIdentifier("managerScheduleContent.weekendMix.ok")
        } message: {
            Text(weekendMixMessage ?? "")
        }
        .sheet(isPresented: $showingCalendarDestinationPicker) {
            let week = calendarWeek
            ScheduleCalendarDestinationPicker(
                events: week?.events ?? [],
                onResult: { addToCalendarMessage = week?.adding(leftOutTo: $0) ?? $0 },
                onDismiss: { showingCalendarDestinationPicker = false }
            )
        }
        .sheet(isPresented: $showingDayPicker) {
            NavigationStack {
                DatePicker(
                    "Day",
                    selection: Binding(
                        get: { selectedDate ?? Date() },
                        set: { applySelectedDay($0) }
                    ),
                    displayedComponents: .date
                )
                .onDayPicked(selectedDate ?? Date()) { showingDayPicker = false }
                .environment(\.calendar, OrganizationRulebookContext.calendar)
                .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                .accessibilityIdentifier("managerScheduleContent.day")
                .datePickerStyle(.graphical)
                .padding()
                .navigationTitle("Choose a day")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingDayPicker = false }
                            .accessibilityIdentifier("managerScheduleContent.done")
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }

    /// Edit booking's Save for a manager schedule booking: a slot button (`namedSlot`) or the start and finish on the
    /// wheels. RULEBOOK 1.160.0 §4.3 `editSlotSave`: a booking saved unchanged stays as stored.
    private func saveManagerBookingEdit(
        _ booking: ManagerSiteBooking,
        start: String,
        end: String,
        breakRemoved: Bool,
        namedSlot: TimeSlot? = nil,
        openedTimes: (start: String, end: String)? = nil
    ) {
        let personName = managerBookingPersonName(booking)
        let updated: ManagerSiteBooking
        if let namedSlot {
            updated = ScheduleBookingEditSave.managerSiteNamedSlot(booking, slot: namedSlot, isBreakRemoved: breakRemoved)
        } else {
            updated = ScheduleBookingEditSave.managerSite(
                booking,
                start: start,
                end: end,
                isBreakRemoved: breakRemoved,
                openedTimes: openedTimes
            )
        }
        let asksOnWheels = namedSlot == nil
            && ScheduleBookingEditSave.asksAboutLeave(booking, saved: updated, start: start, end: end)
        let timesChanged = updated.timeSlot != booking.timeSlot
            || updated.workStartTime != booking.workStartTime
            || updated.workEndTime != booking.workEndTime
            || asksOnWheels
        let rows = timesChanged ? BookingLeaveConflictItems.items(
            for: updated,
            personName: personName,
            holidays: holidayStore.bookings,
            operatives: operativeStore.allOperatives,
            users: userStore.organizationUsers,
            policy: payrollPolicy(for: booking.date)
        ) : []
        leaveGate.runSingle(rows: rows, afterDismiss: true) {
            Task {
                let result = await managerScheduleStore.saveBooking(updated, openedAs: booking)
                Feedback.play(result, success: .bookingEdited)
                if case .refused(let message) = result {
                    bookingEditRefusalMessage = BookingNotSavedOnceUncovered.text(message, person: personName, day: booking.date)
                }
            }
        }
    }

    /// `saveManagerBookingEdit` for a labour booking.
    private func saveLabourBookingEdit(
        _ booking: Booking,
        personName: String,
        start: String,
        end: String,
        breakRemoved: Bool,
        otMultiplierOverride: Double?,
        namedSlot: TimeSlot? = nil,
        openedTimes: (start: String, end: String)? = nil
    ) {
        let updated: Booking
        if let namedSlot {
            updated = ScheduleBookingEditSave.labourNamedSlot(
                booking,
                slot: namedSlot,
                isBreakRemoved: breakRemoved,
                otMultiplierOverride: otMultiplierOverride
            )
        } else {
            updated = ScheduleBookingEditSave.labour(
                booking,
                start: start,
                end: end,
                isBreakRemoved: breakRemoved,
                otMultiplierOverride: otMultiplierOverride,
                openedTimes: openedTimes
            )
        }
        let asksOnWheels = namedSlot == nil
            && ScheduleBookingEditSave.asksAboutLeave(booking, saved: updated, start: start, end: end)
        let timesChanged = updated.timeSlot != booking.timeSlot
            || updated.workStartTime != booking.workStartTime
            || updated.workEndTime != booking.workEndTime
            || asksOnWheels
        let rows = timesChanged ? BookingLeaveConflictItems.items(
            for: updated,
            personName: personName,
            holidays: holidayStore.bookings,
            operatives: operativeStore.allOperatives,
            users: userStore.organizationUsers,
            policy: firebaseBackend.payrollPolicy(for: updated.date)
        ) : []
        leaveGate.runSingle(rows: rows, afterDismiss: true) {
            Task {
                let result = await bookingStore.updateBooking(updated, openedAs: booking)
                ScheduleChangeNotifier.postBookingStoreDidChange()
                Feedback.play(result, success: .bookingEdited)
                if case .refused(let message) = result {
                    bookingEditRefusalMessage = BookingNotSavedOnceUncovered.text(message, person: personName, day: booking.date)
                }
            }
        }
    }

    private func applySelectedDay(_ day: Date) {
        let start = calendar.startOfDay(for: day)
        selectedDate = start
        weekStart = OrganizationWeekSupport.weekStart(containing: start)
        coverSchedule(from: start)
    }

    private func bookingProbe(
        userId: String,
        day: Date,
        timeSlot: ManagerTimeSlot,
        workStart: String?,
        workEnd: String?,
        breakRemoved: Bool,
        locationType: ManagerLocationType,
        locationId: UUID?,
        customLocationName: String?
    ) -> ManagerSiteBooking {
        ManagerSiteBooking(
            userId: userId,
            date: calendar.startOfDay(for: day),
            timeSlot: timeSlot,
            locationType: locationType,
            locationId: locationId,
            customLocationName: customLocationName,
            workStartTime: workStart,
            workEndTime: workEnd,
            isBreakRemoved: breakRemoved
        )
    }

    private func wouldClashProbe(on date: Date, probe: ManagerSiteBooking, ignoringBookingId: UUID? = nil) -> Bool {
        // RULEBOOK 1.53.0 §5: the day before, the day and the day after (overnight bookings either way), in one
        // `bookingRequestClashIds` call under the working-hours state.
        let policy = payrollPolicy(for: date)
        let calendar = OrganizationRulebookContext.calendar
        let days = [-1, 0, 1].compactMap { calendar.date(byAdding: .day, value: $0, to: calendar.startOfDay(for: date)) }
        let own = BookingClashWindow.ownOverlaps(
            with: probe,
            manager: days.flatMap { mySiteBookings(on: $0) }.filter { $0.id != ignoringBookingId },
            operative: days.flatMap { myOperativeBookings(on: $0) },
            policy: policy
        )
        return !own.manager.isEmpty || !own.operative.isEmpty
    }

    private func isDuplicateBooking(
        on day: Date,
        timeSlot: ManagerTimeSlot,
        workStart: String?,
        workEnd: String?,
        breakRemoved: Bool,
        locationType: ManagerLocationType,
        locationId: UUID?,
        customLocationName: String?,
        otMultiplierOverride: Double?,
        ignoringBookingId: UUID? = nil
    ) -> Bool {
        // RULEBOOK 1.20.2 §2 `isSameBookingRequest`: same slot, place and — for custom hours — the same start, finish
        // and break; and the same overtime rate (1.125.0). `mySiteBookings` are already this person's, so the person is
        // the same on both sides.
        let request = RulebookBookingRequest(
            personId: "me",
            dayKey: OrganizationRulebookContext.dayKey(day),
            timeSlot: timeSlot.rawValue,
            locationType: locationType.rawValue,
            locationId: locationId?.uuidString,
            customLocationName: customLocationName,
            workStartTime: workStart,
            workEndTime: workEnd,
            isBreakRemoved: breakRemoved,
            otMultiplierOverride: otMultiplierOverride
        )
        return mySiteBookings(on: day)
            .filter { $0.id != ignoringBookingId }
            .contains { existing in
                var stored = existing.bookingRequest
                stored.personId = "me"
                return CanonicalBusinessEngine.isSameBookingRequest(stored, request)
            }
    }

    private func locationNameString(for b: ManagerSiteBooking) -> String {
        if b.locationType == .office || b.locationType == .workingFromHome || b.locationType == .siteSurvey {
            return b.locationType.displayName
        }
        if b.locationType == .custom {
            let n = b.customLocationName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return n.isEmpty ? "Custom" : n
        }
        if let id = b.locationId,
           let p = projectStore.projects.first(where: { $0.id == id }) ?? projectStore.smallWorks.first(where: { $0.id == id }) {
            return "\(p.jobNumber) \(p.siteName)"
        }
        return "Site"
    }

    private func newBookingSummaryLabel(timeSlot: ManagerTimeSlot, workStart: String?, workEnd: String?, breakRemoved: Bool, day: Date) -> String {
        let probe = bookingProbe(
            userId: "",
            day: day,
            timeSlot: timeSlot,
            workStart: workStart,
            workEnd: workEnd,
            breakRemoved: breakRemoved,
            locationType: .office,
            locationId: nil,
            customLocationName: nil
        )
        return probe.scheduleLabel(policy: payrollPolicy(for: day))
    }

    private func secondBookingMessage(existing: [ManagerSiteBooking], newLabel: String, day: Date) -> String {
        let policy = payrollPolicy(for: day)
        let lines = existing.map { "• \($0.scheduleLabel(policy: policy)) — \(locationNameString(for: $0))" }.joined(separator: "\n")
        return "You already have:\n\(lines)\n\nAdd: \(newLabel)?"
    }

    private func runBookingFlow(
        days: [Date],
        timeSlot: ManagerTimeSlot,
        workStart: String?,
        workEnd: String?,
        breakRemoved: Bool,
        locationType: ManagerLocationType,
        locationId: UUID?,
        customLocationName: String?,
        replaceBookingId: UUID? = nil,
        allowOverlap: Bool = false,
        overtimeRate: Double? = nil
    ) {
        guard let uid = firebaseBackend.currentUser?.uid else { return }
        let normalizedDays = days.map { calendar.startOfDay(for: $0) }
        // RULEBOOK 1.13.1 §4.3: one request never mixes weekdays and weekend days, and a new Saturday or Sunday
        // booking is custom hours (`bookingDaysMixWeekdayAndWeekend`, `allowedTimeSlotsOnDay`).
        if let message = CanonicalBusinessEngine.weekendWeekdayMixRefusal(for: normalizedDays, calendar: calendar) {
            weekendMixMessage = message
            return
        }
        if replaceBookingId == nil, !ManagerTimeSlot.offered(on: normalizedDays).contains(timeSlot) {
            return
        }
        // RULEBOOK 1.16.0 §5, §9: a time overlap with something already on your schedule is an orange row in the same
        // conflict list as the purple leave rows (`BOOKING_CONFLICTS_HEADING`), ticked to book anyway or ✕ to drop
        // that day (web `BookingConflictRows`). Annual leave is `bookingLeaveConflicts` in `commit`.
        let conflictPersonKey = userStore.currentUser?.id ?? uid
        let conflictPersonName = userStore.currentUser?.fullName ?? "You"
        var clashRows: [BookingConflictItem] = []
        if !allowOverlap {
            for day in normalizedDays {
                let dayKey = OrganizationRulebookContext.dayKey(day)
                if isDuplicateBooking(
                    on: day,
                    timeSlot: timeSlot,
                    workStart: workStart,
                    workEnd: workEnd,
                    breakRemoved: breakRemoved,
                    locationType: locationType,
                    locationId: locationId,
                    customLocationName: customLocationName,
                    otMultiplierOverride: storedOvertimeRate(overtimeRate, timeSlot: timeSlot, on: day),
                    ignoringBookingId: replaceBookingId
                ) {
                    clashRows.append(.doubleBooking(
                        personKey: conflictPersonKey,
                        dayKey: dayKey,
                        personName: conflictPersonName,
                        detail: "Already booked · this matches a booking you already have"
                    ))
                    continue
                }
                let probe = bookingProbe(
                    userId: uid,
                    day: day,
                    timeSlot: timeSlot,
                    workStart: workStart,
                    workEnd: workEnd,
                    breakRemoved: breakRemoved,
                    locationType: locationType,
                    locationId: locationId,
                    customLocationName: customLocationName
                )
                if wouldClashProbe(on: day, probe: probe, ignoringBookingId: replaceBookingId) {
                    let policy = payrollPolicy(for: day)
                    let existing = BookingClashWindow.ownOverlaps(
                        with: probe,
                        manager: mySiteBookings(on: day).filter { $0.id != replaceBookingId },
                        operative: myOperativeBookings(on: day),
                        policy: policy
                    )
                    let lines = existing.manager.map { "\($0.scheduleLabel(policy: policy)) — \(locationNameString(for: $0))" }
                        + existing.operative.map { "\($0.scheduleLabel(policy: policy)) — \(operativeBookingTitle($0))" }
                    clashRows.append(.doubleBooking(
                        personKey: conflictPersonKey,
                        dayKey: dayKey,
                        personName: conflictPersonName,
                        detail: (["Already booked"] + lines).joined(separator: " · ")
                    ))
                }
            }
        }

        let clashRowsToDecide = clashRows
        let commit: () -> Void = {
            // RULEBOOK 1.16.0 §5, §9 `bookingLeaveConflicts`: leave on the chosen days is ticked or dropped first;
            // dropping every day saves nothing.
            let me = self.userStore.currentUser
            let leavePerson = me.map {
                BookingLeaveConflictInputs.person(
                    user: $0, operatives: self.operativeStore.allOperatives, users: self.userStore.organizationUsers
                )
            } ?? BookingLeaveConflictInputs.withLeaveCheckPerson(
                BookingLeaveConflictInputs.Person(id: uid, userId: uid),
                operatives: self.operativeStore.allOperatives, users: self.userStore.organizationUsers
            )
            let probeSlot = normalizedDays.first.map {
                self.bookingProbe(
                    userId: uid, day: $0, timeSlot: timeSlot, workStart: workStart, workEnd: workEnd,
                    breakRemoved: breakRemoved, locationType: locationType, locationId: locationId,
                    customLocationName: customLocationName
                )
            }
            let leaveRows = BookingLeaveConflictItems.items(
                booked: [.init(person: leavePerson, name: me?.fullName ?? "You")],
                dates: normalizedDays,
                holidays: self.holidayStore.bookings,
                users: self.userStore.organizationUsers,
                policy: self.payrollPolicy(for: normalizedDays.first ?? Date()),
                timeSlot: probeSlot?.timeSlot.rawValue ?? timeSlot.rawValue,
                workStartTime: probeSlot?.workStartTime ?? workStart,
                workEndTime: probeSlot?.workEndTime ?? workEnd
            )
            self.leaveGate.run(rows: clashRowsToDecide + leaveRows, afterDismiss: true) { dropped in
                let keptDays = normalizedDays.filter {
                    !dropped.contains("\(leavePerson.id)|\(OrganizationRulebookContext.dayKey($0))")
                }
                guard !keptDays.isEmpty else { return }
            Task { @MainActor in
                Feedback.prepare()
                /// Feedback guide §4: the replaced booking's delete and each day's save, one sound for the action.
                var results: [BookingSaveResult] = []
                // RULEBOOK 1.138.1 §13: an edit (deleted here and saved again below) is not a cancellation, unless every
                // new save is refused: then the booking is really gone.
                let cancelledNotice = BookingCancelledNoticeHold()
                let edited = replaceBookingId.flatMap { rid in
                    self.managerScheduleStore.managerSiteBookings.first { $0.id == rid }
                }
                if let existing = edited {
                    await self.managerScheduleStore.deleteBooking(existing, cancelledNotice: cancelledNotice)
                    let deleted = self.managerScheduleStore.deleteOutcome(of: existing)
                    if case .refused = deleted { results.append(deleted) }
                }
                // Each day saves on its own task, started here exactly as before; the sound waits for them all.
                var saves: [Task<BookingSaveResult, Never>] = []
                var savedDays: [Date] = []
                var saveResults: [BookingSaveResult] = []
                for day in keptDays {
                    if let save = self.saveBooking(
                        date: day,
                        timeSlot: timeSlot,
                        locationType: locationType,
                        locationId: locationId,
                        customLocationName: customLocationName,
                        workStartTime: workStart,
                        workEndTime: workEnd,
                        isBreakRemoved: breakRemoved,
                        overtimeRate: overtimeRate,
                        replacing: edited
                    ) {
                        saves.append(save)
                        savedDays.append(day)
                    }
                }
                for save in saves {
                    let result = await save.value
                    results.append(result)
                    saveResults.append(result)
                }
                if let edited { cancelledNotice.releaseUnlessReplaced(bookingId: edited.id, saves: saveResults) }
                Feedback.play(results: results, success: .bookingSaved)
                // A refused day is said (what it was picked from has closed); one kept on this phone is booked.
                let refused = zip(savedDays, saveResults).compactMap { day, result -> BookLabourRefusals.Row? in
                    guard case .refused(let reason) = result else { return nil }
                    return BookLabourRefusals.Row(name: ScheduleConflictRow.dayTitle(day), reason: reason)
                }
                if !refused.isEmpty {
                    self.bookingEditRefusalMessage = BookLabourRefusals.message(refused, severalPicked: true)
                    // RULEBOOK 1.199.0 §37: the next press books only the rest.
                    self.selectedDates = MyScheduleTickedDays.afterSave(
                        self.selectedDates, asked: normalizedDays,
                        refused: zip(savedDays, saveResults).filter { !$0.1.keepsBooking }.map { $0.0 }
                    )
                }
            }
            }
        }

        if !allowOverlap, clashRows.isEmpty, normalizedDays.count == 1, let only = normalizedDays.first {
            let existing = mySiteBookings(on: only).filter { $0.id != replaceBookingId }
            if !existing.isEmpty {
                let newLabel = newBookingSummaryLabel(
                    timeSlot: timeSlot,
                    workStart: workStart,
                    workEnd: workEnd,
                    breakRemoved: breakRemoved,
                    day: only
                )
                secondBookingDialog = SecondBookingDialog(
                    title: "Another booking this day",
                    message: secondBookingMessage(existing: existing, newLabel: newLabel, day: only),
                    onConfirm: commit
                )
                return
            }
        }
        commit()
    }

    private func shiftSelectedDay(by delta: Int) {
        let base = selectedDate ?? weekDates.first ?? Date()
        let sod = calendar.startOfDay(for: base)
        guard let newDay = calendar.date(byAdding: .day, value: delta, to: sod) else { return }
        selectedDate = newDay
        weekStart = OrganizationWeekSupport.weekStart(containing: newDay)
        coverSchedule(from: newDay)
    }

    private func coverSchedule(from date: Date) {
        guard firebaseBackend.noteScheduleNeedsDate(date) else { return }
        bookingStore.loadData()
        managerScheduleStore.loadData(force: true)
    }

    private func beginEditManagerBooking(_ b: ManagerSiteBooking) {
        managerBookingEditTarget = b
    }

    private func managerBookingPersonName(_ booking: ManagerSiteBooking) -> String {
        let match = userStore.organizationUsers.first { $0.id == booking.userId }
            ?? ((userStore.displayUser ?? userStore.currentUser)?.id == booking.userId
                ? (userStore.displayUser ?? userStore.currentUser) : nil)
        if let match {
            let name = match.fullName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
            let email = match.email.trimmingCharacters(in: .whitespacesAndNewlines)
            if !email.isEmpty { return email }
        }
        return "Booking"
    }

    private func myScheduleEditSubtitle(date: Date, locationTitle: String) -> String {
        let formatter = OrganizationWeekSupport.formatter("EEE d MMM")
        return "\(formatter.string(from: date)) · \(locationTitle)"
    }

    private var dayStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(weekDates, id: \.self) { date in
                    dayButton(date: date)
                }
            }
            .padding(.horizontal, PPMetrics.screenGutter)
        }
        .padding(.vertical, 10)
        // Runs edge to edge across the navy header.
        .padding(.horizontal, -PPMetrics.screenGutter)
    }

    private func dayButton(date: Date) -> some View {
        let isSelected = calendar.isDate(date, inSameDayAs: selectedDate ?? .distantPast)
        let isMultiSelected = selectedDates.contains(calendar.startOfDay(for: date))
        let hasBooking = hasScheduleDot(on: date)
        let hasAnnualLeave = annualLeaveDisplayLabel(on: date) != nil
        let tileShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Button(action: { selectedDate = date }) {
            VStack(spacing: 4) {
                Text(dayLabel(date))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isSelected ? PPColor.navy.opacity(0.65) : PPColor.onNavySecondary)
                Text("\(calendar.component(.day, from: date))")
                    .font(.system(.title2, design: .rounded))
                    .fontWeight(isSelected ? Font.Weight.bold : Font.Weight.semibold)
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? PPColor.navy : Color.white)
                HStack(spacing: 3) {
                    if hasAnnualLeave {
                        Circle()
                            .fill(PPFamily.trade.top)
                            .frame(width: 6, height: 6)
                    }
                    if hasBooking {
                        Circle()
                            .fill(PPColor.glow)
                            .frame(width: 6, height: 6)
                    }
                }
                .frame(height: 6)
            }
            .frame(width: 48, height: 64)
            .background(tileShape.fill(isSelected ? Color.white : PPColor.onNavyFill))
            .overlay(
                tileShape.strokeBorder(
                    isMultiSelected ? PPColor.glow : PPColor.onNavyStroke,
                    lineWidth: isMultiSelected ? 2 : 0.5
                )
            )
        }
        .accessibilityIdentifier("managerScheduleContent.day2")
        .buttonStyle(PlainButtonStyle())
        .simultaneousGesture(TapGesture().onEnded {
            guard isMultiDaySelectionEnabled else { return }
            let key = calendar.startOfDay(for: date)
            if selectedDates.contains(key) {
                selectedDates.remove(key)
            } else if let message = CanonicalBusinessEngine.weekendWeekdayMixRefusal(for: Array(selectedDates) + [key], calendar: calendar) {
                // RULEBOOK 1.13.1 `bookingDaysMixWeekdayAndWeekend`: weekdays and weekend days are booked separately.
                weekendMixMessage = message
            } else {
                selectedDates.insert(key)
            }
        })
    }

    private func dayLabel(_ date: Date) -> String {
        OrganizationWeekSupport.text(date, format: "EEE")
    }
    
    private func fullDateLabel(_ date: Date) -> String {
        OrganizationWeekSupport.text(date, format: "EEEE d MMMM")
    }

    private func dashedAddBookingButton() -> some View {
        Button {
            addBookingDay = AddBookingDay(date: selectedDate ?? Date())
        } label: {
            Text("+ Add booking")
                .font(.body.weight(.semibold))
                .foregroundStyle(PPColor.brand)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
                .background(
                    PPColor.card,
                    in: RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous)
                        .strokeBorder(PPColor.brand.opacity(0.45), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                )
        }
        .accessibilityIdentifier("managerScheduleContent.addBooking2")
        .buttonStyle(PPPressableButtonStyle())
    }

    /// Navy header (Daily overview style): day navigator, the day's numbers, then the multi-day controls.
    private func managerNavyHeader(
        day: Date,
        bookingCount: Int,
        paidHours: Double,
        daysBookedInWeek: Int
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            MyScheduleDayNavigatorCard(
                day: day,
                onPrev: { shiftSelectedDay(by: -1) },
                onNext: { shiftSelectedDay(by: 1) },
                onSelectDay: { showingDayPicker = true }
            )

            HStack(alignment: .top, spacing: 12) {
                PPStat(value: "\(bookingCount)", label: bookingCount == 1 ? "Booking" : "Bookings")
                PPStatDivider()
                PPStat(value: ScheduleCoverageFormat.hours(paidHours), label: "Total hrs")
                PPStatDivider()
                PPStat(value: "\(daysBookedInWeek)/\(weekDates.count)", label: "Days booked this week")
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 18)

            HStack(spacing: 8) {
                Button {
                    isMultiDaySelectionEnabled.toggle()
                    if isMultiDaySelectionEnabled {
                        selectedDates = [calendar.startOfDay(for: day)]
                    } else {
                        selectedDates = []
                    }
                } label: {
                    PPOnNavyPill(
                        text: isMultiDaySelectionEnabled ? "Booking \(max(selectedDates.count, 1)) days" : "Book more than one day",
                        symbol: isMultiDaySelectionEnabled ? "checkmark.circle.fill" : "calendar"
                    )
                }
                .accessibilityIdentifier("managerScheduleContent.bookingDays")
                .buttonStyle(PPPressableButtonStyle())
                Spacer()
                if isMultiDaySelectionEnabled {
                    Button {
                        selectedDates = []
                    } label: {
                        PPOnNavyPill(text: "Clear", symbol: "xmark")
                    }
                    .accessibilityIdentifier("managerScheduleContent.clear")
                    .buttonStyle(PPPressableButtonStyle())
                }
            }
            .padding(.top, 18)

            if isMultiDaySelectionEnabled {
                dayStrip
                    .padding(.top, 4)
            }
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 12)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    private func dayContent(for day: Date) -> some View {
        let policy = firebaseBackend.payrollPolicy(for: day)
        let bookings = mySiteBookings(on: day)
        let operativeBookings = myOperativeBookings(on: day)
        let holidayBookings = myHolidayBookings(on: day)
        let annualLeaveLabel = annualLeaveDisplayLabel(on: day)
        let annualLeaveSlotForDay = annualLeaveTimeSlot(on: day)
        let segments = mergedDaySegments(manager: bookings, operative: operativeBookings, day: day, policy: policy)
        let daysBookedInWeek = weekDates.filter { hasScheduleDot(on: $0) }.count
        // Review (11 Nov): the day before too, so a night shift that runs into this morning is a clash here.
        let dayBefore = calendar.date(byAdding: .day, value: -1, to: day) ?? day
        let clashMarkers = myScheduleClashMarkerMap(
            manager: mySiteBookings(on: dayBefore) + bookings,
            operative: myOperativeBookings(on: dayBefore) + operativeBookings,
            userStore: userStore,
            operativeStore: operativeStore,
            organizationSettings: firebaseBackend.currentOrganization?.settings,
            resolutionStore: resolutionStore,
            fallbackPolicy: policy,
            placeLabel: { b in (projectStore.projects.first(where: { $0.id == b.projectId }) ?? projectStore.smallWorks.first(where: { $0.id == b.projectId })).map { "\($0.jobNumber) \($0.siteName)" } ?? "Scheduled work" },
            managerPlaceLabel: { locationNameString(for: $0) }
        )
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                managerNavyHeader(
                    day: day,
                    bookingCount: bookings.count + operativeBookings.count,
                    paidHours: segments.totalPaidHours,
                    daysBookedInWeek: daysBookedInWeek
                )

                VStack(alignment: .leading, spacing: 0) {
                    MyScheduleTodaysHoursCard(
                        day: day,
                        policy: policy,
                        segments: segments,
                        workIntervals: ScheduleHoursTimelineSupport.workIntervals(
                            manager: bookings,
                            operative: operativeBookings,
                            policy: policy
                        ),
                        annualLeaveLabel: annualLeaveLabel,
                        annualLeaveTimeSlot: annualLeaveSlotForDay
                    )
                    .padding(.top, 20)

                    if !holidayBookings.isEmpty {
                        PPSectionHeader("Annual leave")
                        PPGroupedCard {
                            ForEach(holidayBookings) { holiday in
                                Button {
                                    NotificationCenter.default.post(name: NSNotification.Name("openHoliday"), object: nil)
                                } label: {
                                    PPMenuRowLabel(
                                        title: "Annual Leave",
                                        symbol: "sun.max.fill",
                                        family: .trade,
                                        detail: holiday.timeSlot == .fullDay ? "Full Day" : holiday.timeSlot.rawValue
                                    )
                                }
                                .accessibilityIdentifier("managerScheduleContent.row.\(holiday.id).openholiday")
                                .buttonStyle(PPMenuRowButtonStyle())
                                if holiday.id != holidayBookings.last?.id {
                                    PPRowDivider()
                                }
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
                    }

                    PPSectionHeader("Bookings")
                    VStack(alignment: .leading, spacing: 10) {
                        if bookings.isEmpty && operativeBookings.isEmpty {
                            HStack(spacing: 13) {
                                PPIconTile(symbol: "calendar", family: .system, size: PPMetrics.menuIcon)
                                Text("No bookings for this day.")
                                    .font(.body)
                                    .foregroundStyle(.secondary)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .myScheduleCard(cornerRadius: PPMetrics.rowCardRadius)
                        } else if !bookings.isEmpty {
                            ForEach(bookings) { b in
                                bookingRow(b: b, clashMarker: clashMarkers[b.id.uuidString])
                            }
                        }
                        dashedAddBookingButton()
                            .padding(.top, 4)
                    }

                    if !operativeBookings.isEmpty {
                        PPSectionHeader("Project / small works")
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(operativeBookings) { b in
                                MyScheduleBookingStripeRow(
                                    family: .sites,
                                    symbol: "hammer.fill",
                                    title: operativeBookingTitle(b),
                                    subtitle: operativeBookingClockSubtitle(b, day: day, policy: policy),
                                    otChip: operativeBookingOtChipText(b, policy: policy),
                                    showActions: true,
                                    onEdit: {
                                        operativeBookingEditTarget = b
                                    },
                                    // RULEBOOK 1.33.0 §2 `bookingRemoveAction`.
                                    onDelete: bookingStore.canDeleteBooking(b) ? {
                                        Task {
                                            await bookingStore.deleteBooking(b)
                                            Feedback.play(bookingStore.deleteOutcome(of: b), success: .bookingDeleted)
                                        }
                                    } : nil,
                                    pendingSyncEntityId: b.id.uuidString,
                                    clashMarker: clashMarkers[b.id.uuidString],
                                    note: b.noteForPerson
                                )
                            }
                        }
                    }

                    Text("Tap + Add booking to choose company locations, projects, or small works.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.top, 20)
                        .padding(.bottom, 12)
                    addManagerWeekToCalendarButton
                }
                .padding(.bottom, 28)
                .ppContentSheet()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func bookingRow(b: ManagerSiteBooking, clashMarker: RulebookMyScheduleClashMarker? = nil) -> some View {
        let p = payrollPolicy(for: b.date)
        return MyScheduleBookingStripeRow(
            family: myScheduleLocationFamily(b.locationType),
            symbol: myScheduleLocationSymbol(b.locationType),
            title: locationNameString(for: b),
            subtitle: managerBookingClockSubtitle(b, day: b.date, policy: p),
            otChip: managerBookingOtChipText(b, policy: p),
            showActions: true,
            onEdit: { beginEditManagerBooking(b) },
            // RULEBOOK 1.33.0 §2 `bookingRemoveAction`: Delete only for the people who may delete it.
            onDelete: managerScheduleStore.canDeleteBooking(b) ? {
                Task {
                    await managerScheduleStore.deleteBooking(b)
                    Feedback.play(managerScheduleStore.deleteOutcome(of: b), success: .bookingDeleted)
                }
            } : nil,
            pendingSyncEntityId: b.id.uuidString,
            clashMarker: clashMarker
        )
    }

    private func expandableLocationRow(title: String, isExpanded: Bool, onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            HStack {
                Text(title)
                    .font(.system(size: 15))
                    .foregroundStyle(ProjectWorksRevampColors.ink)
                    .lineLimit(1)
                Spacer()
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 14)
            .background(ProjectWorksRevampColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
            )
        }
        .accessibilityIdentifier("managerScheduleContent.chevronDown")
        .buttonStyle(.plain)
    }
    
    private func standardLocationRow(
        title: String,
        type: ManagerLocationType,
        customName: String? = nil,
        isExpanded: Bool,
        day: Date
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    expandedLocationId = nil
                    if type == .custom {
                        expandedStandardLocation = nil
                        if expandedCustomLocationName == customName {
                            expandedCustomLocationName = nil
                        } else {
                            expandedCustomLocationName = customName
                        }
                    } else {
                        expandedCustomLocationName = nil
                        if expandedStandardLocation == type {
                            expandedStandardLocation = nil
                        } else {
                            expandedStandardLocation = type
                        }
                    }
                }
            } label: {
                HStack {
                    Text(title)
                        .font(.system(size: 15))
                        .foregroundStyle(ProjectWorksRevampColors.ink)
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.muted)
                }
                .padding(.vertical, 12)
                .padding(.horizontal, 14)
                .background(ProjectWorksRevampColors.surface)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
                )
            }
            .accessibilityIdentifier("managerScheduleContent.chevronDown2")
            .buttonStyle(.plain)
            if isExpanded {
                slotButtons(day: day, locationType: type, locationId: nil, customLocationName: customName)
            }
        }
    }

    private func slotButtons(day: Date, locationType: ManagerLocationType, locationId: UUID?, customLocationName: String? = nil) -> some View {
        let daysToBook: [Date] = {
            if isMultiDaySelectionEnabled, !selectedDates.isEmpty {
                return selectedDates.map { calendar.startOfDay(for: $0) }.sorted()
            }
            return [calendar.startOfDay(for: day)]
        }()
        // RULEBOOK 1.13.1 §4.3 `allowedTimeSlotsOnDay`: Saturday and Sunday are custom hours only.
        let offered = ManagerTimeSlot.offered(on: daysToBook)
        return VStack(alignment: .leading, spacing: 10) {
            // RULEBOOK 1.17.0 `weekendBookingNotes`: one note for the whole selection, each day under its own rules.
            if let first = daysToBook.first {
                WeekendBookingNoteView(days: daysToBook, policy: payrollPolicy(for: first))
            }
            HStack(spacing: 14) {
                ForEach([ManagerTimeSlot.fullDay, ManagerTimeSlot.morning, ManagerTimeSlot.afternoon].filter { offered.contains($0) }, id: \.self) { slot in
                    Button(slot.displayName) {
                        runBookingFlow(
                            days: daysToBook,
                            timeSlot: slot,
                            workStart: nil,
                            workEnd: nil,
                            breakRemoved: false,
                            locationType: locationType,
                            locationId: locationId,
                            customLocationName: customLocationName
                        )
                    }
                    .accessibilityIdentifier("managerScheduleContent.row.\(slot).slotButtons")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.ink)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(ProjectWorksRevampColors.blue.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            HStack(spacing: 14) {
                Button("Custom…") {
                    customHoursContext = CustomHoursEditorContext(
                        days: daysToBook,
                        locationType: locationType,
                        locationId: locationId,
                        customLocationName: customLocationName
                    )
                }
                .accessibilityIdentifier("managerScheduleContent.custom")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(ProjectWorksRevampColors.upcomingAmber)
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .background(ProjectWorksRevampColors.upcomingAmber.opacity(0.14))
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                Spacer(minLength: 0)
            }
        }
        .padding(.leading, 14)
        .padding(.bottom, 12)
    }

    /// RULEBOOK 1.32.0 §25 (decision A): stored only when the rate differs from this day's organisation rate
    /// (`overtimeMultiplierCreateFields`); custom hours only.
    private func storedOvertimeRate(_ chosen: Double?, timeSlot: ManagerTimeSlot, on day: Date) -> Double? {
        timeSlot == .customHours ? CanonicalBusinessEngine.createOtMultiplierOverride(chosen: chosen, on: day) : nil
    }

    /// Returns the save's task (started at once, as before) so the action plays one feedback sound for every day.
    @discardableResult
    private func saveBooking(
        date: Date,
        timeSlot: ManagerTimeSlot,
        locationType: ManagerLocationType,
        locationId: UUID?,
        customLocationName: String? = nil,
        workStartTime: String? = nil,
        workEndTime: String? = nil,
        isBreakRemoved: Bool = false,
        overtimeRate: Double? = nil,
        replacing: ManagerSiteBooking? = nil
    ) -> Task<BookingSaveResult, Never>? {
        guard let uid = firebaseBackend.currentUser?.uid else { return nil }
        let b = ManagerSiteBooking(
            userId: uid,
            date: date,
            timeSlot: timeSlot,
            locationType: locationType,
            locationId: locationId,
            customLocationName: customLocationName,
            workStartTime: workStartTime,
            workEndTime: workEndTime,
            isBreakRemoved: isBreakRemoved,
            otMultiplierOverride: storedOvertimeRate(overtimeRate, timeSlot: timeSlot, on: date)
        )
        return Task {
            await managerScheduleStore.saveBooking(b, replacing: replacing)
        }
    }

    private var myManagerBookingsThisWeek: [ManagerSiteBooking] {
        let ids = signedInAccountIds
        guard !ids.isEmpty else { return [] }
        return managerScheduleStore.managerSiteBookings.filter { booking in
            ids.contains(booking.userId) &&
            weekDates.contains { calendar.isDate(booking.date, inSameDayAs: $0) }
        }
    }

    private var myOperativeBookingsThisWeek: [Booking] {
        weekDates.flatMap { myOperativeBookings(on: $0) }
    }

    /// RULEBOOK 1.153.0 §10 `scheduleCalendarEvents` over the week's bookings shown here.
    private var calendarWeek: ScheduleCalendarWeek? {
        ScheduleCalendarInput.week(
            bookings: myOperativeBookingsThisWeek,
            managerBookings: myManagerBookingsThisWeek,
            jobs: projectStore.projects + projectStore.smallWorks
        )
    }

    private var addManagerWeekToCalendarButton: some View {
        Button {
            if let message = ScheduleCalendarWeek.nothingToAddMessage(calendarWeek) {
                addToCalendarMessage = message
            } else {
                showingCalendarDestinationPicker = true
            }
        } label: {
            Label("Add this week to Calendar", systemImage: "calendar.badge.plus")
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
        }
        .accessibilityIdentifier("managerScheduleContent.noBookingsThisWeekToAdd")
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.roundedRectangle(radius: PPMetrics.rowCardRadius))
        .tint(PPColor.brand)
        .padding(.top, 4)
    }
}

/// The days ticked under "Book more than one day" once some of them were refused: those stay ticked, the others of that
/// save lose their tick (they are booked, or were left out by the person). A day ticked meanwhile stays.
enum MyScheduleTickedDays {
    static func afterSave(_ ticked: Set<Date>, asked: [Date], refused: [Date]) -> Set<Date> {
        ticked.subtracting(Set(asked).subtracting(refused))
    }
}

// MARK: - Manager self-booking location picker (from + Add booking)

private struct AddBookingDay: Identifiable {
    let date: Date
    var id: Date { date }
}

/// The search on "Book yourself in": RULEBOOK §10 names `worksListSearch` for the website's boxes there — a job's number,
/// site name, address and client. A number and site name typed as one piece ("C123 Station") is still found.
enum SelfBookingJobSearch {
    static let noMatchesText = "No matches"

    static func jobs(_ jobs: [Project], query: String) -> [Project] {
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !typed.isEmpty else { return jobs }
        let found = Set(CanonicalBusinessEngine.worksListSearch(jobs, query: query).map(\.id))
        return jobs.filter { found.contains($0.id) || "\($0.jobNumber) \($0.siteName)".lowercased().contains(typed) }
    }
}

fileprivate struct ManagerSelfBookingLocationPickerSheet: View {
    let day: Date
    let policy: OrgPayrollTimePolicy
    let companyCustomLocations: [String]
    let showOffice: Bool
    let showWorkingFromHome: Bool
    let showSiteSurvey: Bool
    let projects: [Project]
    let smallWorks: [Project]
    let myManagedProjects: [Project]
    let myManagedSmallWorks: [Project]
    /// Location, job, custom name, slot, custom start / end, and the overtime rate (nil = the organisation's).
    let onBook: (ManagerLocationType, UUID?, String?, ManagerTimeSlot, String?, String?, Double?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var searchText = ""

    fileprivate struct BookingTarget: Identifiable, Hashable {
        let id: String
        let title: String
        let subtitle: String?
        let locationType: ManagerLocationType
        let locationId: UUID?
        let customLocationName: String?
    }

    private var normalizedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var companyTargets: [BookingTarget] {
        var rows: [BookingTarget] = []
        if showOffice {
            rows.append(BookingTarget(id: "office", title: "Office", subtitle: nil, locationType: .office, locationId: nil, customLocationName: nil))
        }
        if showWorkingFromHome {
            rows.append(BookingTarget(id: "wfh", title: "Working from home", subtitle: nil, locationType: .workingFromHome, locationId: nil, customLocationName: nil))
        }
        if showSiteSurvey {
            rows.append(BookingTarget(id: "survey", title: "Site survey", subtitle: nil, locationType: .siteSurvey, locationId: nil, customLocationName: nil))
        }
        for custom in companyCustomLocations {
            rows.append(BookingTarget(id: "custom-\(custom)", title: custom, subtitle: "Custom location", locationType: .custom, locationId: nil, customLocationName: custom))
        }
        return rows
    }

    private func projectTargets(_ list: [Project], prefix: String) -> [BookingTarget] {
        list.map { p in
            BookingTarget(
                id: "\(prefix)-\(p.id.uuidString)",
                title: "\(p.jobNumber) \(p.siteName)",
                subtitle: p.client.name.isEmpty ? nil : p.client.name,
                // "project" and "managed-project" ("My projects and small works"); before, a project picked from the
                // second list was saved as a small work.
                locationType: ManagerSelfBookingTargetKind.locationType(forTargetPrefix: prefix),
                locationId: p.id,
                customLocationName: nil
            )
        }
    }

    private var filteredCompanyTargets: [BookingTarget] {
        guard !normalizedSearch.isEmpty else { return companyTargets }
        return companyTargets.filter { $0.title.lowercased().contains(normalizedSearch) }
    }

    private var filteredProjects: [BookingTarget] {
        projectTargets(SelfBookingJobSearch.jobs(projects, query: searchText), prefix: "project")
    }

    private var filteredSmallWorks: [BookingTarget] {
        projectTargets(SelfBookingJobSearch.jobs(smallWorks, query: searchText), prefix: "small")
    }

    private var filteredManagedTargets: [BookingTarget] {
        projectTargets(SelfBookingJobSearch.jobs(myManagedProjects, query: searchText), prefix: "managed-project")
            + projectTargets(SelfBookingJobSearch.jobs(myManagedSmallWorks, query: searchText), prefix: "managed-small")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Book yourself in")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(ProjectWorksRevampColors.ink)
                        Text(day.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: OrganizationRulebookContext.timeZone)))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(ProjectWorksRevampColors.muted)
                    }

                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .foregroundStyle(ProjectWorksRevampColors.muted)
                        TextField("Search office, project, small works...", text: $searchText)
                            .accessibilityIdentifier("managerSelfBookingLocationPicker.searchOfficeProjectSmallWorks")
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .background(ProjectWorksRevampColors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
                    )

                    sectionTitle("Company locations")
                    if filteredCompanyTargets.isEmpty, !companyTargets.isEmpty {
                        staticInfoRow(SelfBookingJobSearch.noMatchesText)
                    } else {
                        cardList(filteredCompanyTargets)
                    }

                    sectionTitle("My projects and small works")
                    if filteredManagedTargets.isEmpty {
                        // Own jobs the search does not find are not "none assigned".
                        staticInfoRow(
                            myManagedProjects.isEmpty && myManagedSmallWorks.isEmpty
                                ? "No projects or small works assigned to you."
                                : SelfBookingJobSearch.noMatchesText
                        )
                    } else {
                        cardList(filteredManagedTargets)
                    }

                    sectionTitle("Jobs")
                    VStack(spacing: 8) {
                        NavigationLink {
                            ManagerSelfBookingJobListView(
                                title: "Projects",
                                day: day,
                                policy: policy,
                                targets: filteredProjects,
                                noMatches: filteredProjects.isEmpty && !projects.isEmpty,
                                onBook: onBook
                            )
                        } label: {
                            navRow(title: "Projects", subtitle: "\(filteredProjects.count) active")
                        }
                        .accessibilityIdentifier("managerSelfBookingLocationPicker.projects")
                        .buttonStyle(.plain)
                        NavigationLink {
                            ManagerSelfBookingJobListView(
                                title: "Small works",
                                day: day,
                                policy: policy,
                                targets: filteredSmallWorks,
                                noMatches: filteredSmallWorks.isEmpty && !smallWorks.isEmpty,
                                onBook: onBook
                            )
                        } label: {
                            navRow(title: "Small works", subtitle: "\(filteredSmallWorks.count) active")
                        }
                        .accessibilityIdentifier("managerSelfBookingLocationPicker.smallWorks")
                        .buttonStyle(.plain)
                    }
                }
                .padding(16)
            }
            .background(ProjectWorksRevampColors.canvas.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") { dismiss() }
                        .accessibilityIdentifier("managerSelfBookingLocationPicker.close")
                }
            }
        }
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(ProjectWorksRevampColors.muted)
            .textCase(.uppercase)
            .tracking(0.4)
    }

    private func cardList(_ targets: [BookingTarget]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(targets.enumerated()), id: \.element.id) { idx, target in
                NavigationLink {
                    ManagerSelfBookingEntryView(
                        day: day,
                        policy: policy,
                        target: target,
                        onSave: { slot, customStart, customEnd, overtimeRate in
                            onBook(target.locationType, target.locationId, target.customLocationName, slot, customStart, customEnd, overtimeRate)
                        }
                    )
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(target.title)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(ProjectWorksRevampColors.ink)
                            if let subtitle = target.subtitle, !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.system(size: 11))
                                    .foregroundStyle(ProjectWorksRevampColors.muted)
                            }
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(ProjectWorksRevampColors.muted)
                    }
                    .padding(.vertical, 11)
                    .padding(.horizontal, 12)
                }
                .accessibilityIdentifier("managerSelfBookingLocationPicker.row.\(target.id).chevronRight")
                .buttonStyle(.plain)
                if idx < targets.count - 1 {
                    Divider().padding(.leading, 12)
                }
            }
        }
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
        )
    }

    private func staticInfoRow(_ text: String) -> some View {
        HStack(spacing: 10) {
            Text(text)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(ProjectWorksRevampColors.muted)
            Spacer()
        }
        .padding(.vertical, 11)
        .padding(.horizontal, 12)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
        )
    }

    private func navRow(title: String, subtitle: String) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(ProjectWorksRevampColors.ink)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(ProjectWorksRevampColors.muted)
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(ProjectWorksRevampColors.muted)
        }
        .padding(.vertical, 11)
        .padding(.horizontal, 12)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
        )
    }
}

fileprivate struct ManagerSelfBookingEntryView: View {
    let day: Date
    let policy: OrgPayrollTimePolicy
    let target: ManagerSelfBookingLocationPickerSheet.BookingTarget
    /// Slot, custom start / end, and the overtime rate on screen (nil = the organisation's, RULEBOOK 1.32.0 §25).
    let onSave: (ManagerTimeSlot, String?, String?, Double?) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var selectedSlot: ManagerTimeSlot = .fullDay
    /// RULEBOOK 1.32.0 §25 (decision A): custom hours show the rate pre-filled with the organisation's (nil).
    @State private var overtimeRate: Double?
    @State private var startTime: Date
    @State private var endTime: Date
    @State private var errorMessage: String?
    /// Worked out when the times or rate change, never per redraw.
    /// RULEBOOK 1.62.0 §4.3 `bookingHoursBreakdownDays`: "How the hours add up" (Normal / Overtime / Total paid hours).
    @State private var hoursBreakdown: RulebookHoursBreakdown?

    init(
        day: Date,
        policy: OrgPayrollTimePolicy,
        target: ManagerSelfBookingLocationPickerSheet.BookingTarget,
        onSave: @escaping (ManagerTimeSlot, String?, String?, Double?) -> Void
    ) {
        self.day = day
        self.policy = policy
        self.target = target
        self.onSave = onSave
        // RULEBOOK 1.13.1 §4.3: Saturday and Sunday are custom hours only, opened on `weekendCustomHoursDefault`.
        if ManagerTimeSlot.offered(on: [day]).contains(.fullDay) {
            let (start, end) = Self.defaultTimes(for: .fullDay, day: day, policy: policy)
            _startTime = State(initialValue: start)
            _endTime = State(initialValue: end)
        } else {
            let prefill = CanonicalBusinessEngine.customHoursPrefill(on: day, policy: policy)
            // RULEBOOK 1.53.0: wall-clock times in the organisation zone (right on a clock-change day).
            let start = Self.wallClock(minutes: ManagerScheduleInterval.parseMinutes(prefill.start) ?? 7 * 60 + 30, on: day)
            _selectedSlot = State(initialValue: .customHours)
            _startTime = State(initialValue: start)
            _endTime = State(initialValue: Self.wallClock(minutes: ManagerScheduleInterval.parseMinutes(prefill.end) ?? 16 * 60, on: day))
        }
    }

    /// `allowedTimeSlotsOnDay` for this day.
    private var offeredSlots: [ManagerTimeSlot] { ManagerTimeSlot.offered(on: [day]) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(target.title)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(ProjectWorksRevampColors.ink)
                    Text("Standard day set: \(policy.standardDayStart)–\(policy.standardDayEnd)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(ProjectWorksRevampColors.muted)
                }

                timelineCard

                if offeredSlots.contains(.fullDay) || offeredSlots.contains(.morning) || offeredSlots.contains(.afternoon) {
                    HStack(spacing: 8) {
                        if offeredSlots.contains(.fullDay) { presetButton("FULL DAY", slot: .fullDay) }
                        if offeredSlots.contains(.morning) { presetButton("AM", slot: .morning) }
                        if offeredSlots.contains(.afternoon) { presetButton("PM", slot: .afternoon) }
                    }
                }
                WeekendBookingNoteView(day: day, policy: policy)
                if selectedSlot == .customHours, let hoursBreakdown {
                    HoursBreakdownCardView(breakdown: hoursBreakdown)
                }

                VStack(spacing: 10) {
                    DatePicker("Start time", selection: $startTime, displayedComponents: .hourAndMinute)
                        .accessibilityIdentifier("managerSelfBookingEntry.startTime")
                        .datePickerStyle(.compact)
                    DatePicker("End time", selection: $endTime, displayedComponents: .hourAndMinute)
                        .accessibilityIdentifier("managerSelfBookingEntry.endTime")
                        .datePickerStyle(.compact)
                }
                // The pickers show the organisation's wall clock (the times are stored as "HH:mm" there).
                .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                .font(.system(size: 14, weight: .medium))
                .padding(12)
                .background(ProjectWorksRevampColors.surface)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
                )
                .onChange(of: startTime) { _, newValue in
                    leavePresetWhenTimesDiffer()
                    let rounded = BookingHMTimePickerSupport.roundDateToQuarterHour(newValue)
                    if rounded != newValue { startTime = rounded }
                }
                .onChange(of: endTime) { _, newValue in
                    leavePresetWhenTimesDiffer()
                    let rounded = BookingHMTimePickerSupport.roundDateToQuarterHour(newValue)
                    if rounded != newValue { endTime = rounded }
                }

                if selectedSlot == .customHours {
                    // RULEBOOK 1.32.0 §25: `overtimeRateCreateControl` for this day, pre-filled with the organisation's.
                    HStack {
                        Text("Overtime rate")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(ProjectWorksRevampColors.ink)
                        Spacer(minLength: 8)
                        BookingCreateOvertimeRateField(day: day, rate: $overtimeRate)
                            .labelsHidden()
                    }
                    .padding(12)
                    .background(ProjectWorksRevampColors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
                    )
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.red)
                }

                Button("Save booking") {
                    validateAndSave()
                }
                .accessibilityIdentifier("managerSelfBookingEntry.saveBooking")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(ProjectWorksRevampColors.blueFill)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .padding(16)
        }
        .background(ProjectWorksRevampColors.canvas.ignoresSafeArea())
        .navigationTitle("Book yourself in")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: "\(hhmm(startTime))|\(hhmm(endTime))|\(overtimeRate.map { String($0) } ?? "org")", initial: true) { _, _ in
            // Saved with the break kept (`breakRemoved: false`), as the booking flow writes it. RULEBOOK 1.43.0 §25:
            // priced at the rate on screen (nil = the organisation's).
            hoursBreakdown = CanonicalBusinessEngine.hoursBreakdown(
                on: [day],
                start: hhmm(startTime),
                end: hhmm(endTime),
                isBreakRemoved: false,
                fallbackPolicy: policy,
                otMultiplierOverride: overtimeRate
            )
        }
    }

    private var timelineCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(selectedSlot == .customHours ? "Custom hours" : selectedSlot.displayName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(ProjectWorksRevampColors.ink)
            ScheduleHoursTimelineBar(
                day: day,
                policy: policy,
                workIntervals: [],
                workStart: hhmm(startTime),
                workEnd: hhmm(endTime),
                breakIncluded: selectedSlot != .customHours || !policy.breakPaid
            )
            HStack {
                ForEach(["6:00", "9:00", "12:00", "15:00", "18:00"], id: \.self) { tick in
                    Text(tick)
                        .font(.system(size: 9))
                        .foregroundStyle(ProjectWorksRevampColors.muted)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(12)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
        )
    }

    private func presetButton(_ label: String, slot: ManagerTimeSlot) -> some View {
        Button(label) {
            selectedSlot = slot
            let times = Self.defaultTimes(for: slot, day: day, policy: policy)
            startTime = times.start
            endTime = times.end
        }
        .accessibilityIdentifier("managerSelfBookingEntry.\(AccessibilityID.token(label))")
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(selectedSlot == slot ? .white : ProjectWorksRevampColors.ink)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(selectedSlot == slot ? ProjectWorksRevampColors.blueFill : ProjectWorksRevampColors.chipSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(ProjectWorksRevampColors.border, lineWidth: selectedSlot == slot ? 0 : 0.5)
        )
    }

    /// Times that are the preset's own keep it chosen: tapping FULL DAY sets both times itself.
    private func leavePresetWhenTimesDiffer() {
        guard selectedSlot != .customHours else { return }
        let preset = Self.defaultTimes(for: selectedSlot, day: day, policy: policy)
        if minutesFromMidnight(startTime) != minutesFromMidnight(preset.start)
            || minutesFromMidnight(endTime) != minutesFromMidnight(preset.end) {
            selectedSlot = .customHours
        }
    }

    private func validateAndSave() {
        errorMessage = nil
        guard endTime > startTime else {
            errorMessage = "End time must be after start time."
            return
        }
        if selectedSlot == .customHours {
            onSave(.customHours, hhmm(startTime), hhmm(endTime), overtimeRate)
        } else {
            onSave(selectedSlot, nil, nil, nil)
        }
        dismiss()
    }

    /// Always "07:00". A `DateFormatter` without a fixed locale writes "7:00 am" on a phone whose 24-hour setting differs
    /// from its region's, and a stored time like that is read as no time at all (a plain full day).
    private func hhmm(_ date: Date) -> String {
        let minutes = minutesFromMidnight(date)
        return BookingHMTimePickerSupport.format(hour: minutes / 60, minute: minutes % 60)
    }

    private func minutesFromMidnight(_ date: Date) -> Int {
        let comps = OrganizationRulebookContext.calendar.dateComponents([.hour, .minute], from: date)
        return (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
    }

    /// RULEBOOK 1.53.0: the instant showing `minutes` past midnight on the organisation's wall clock on `day` (an
    /// hour/minute set, never midnight plus minutes, so a clock-change day reads right).
    static func wallClock(minutes: Int, on day: Date) -> Date {
        OrganizationWeekSupport.wallClock(minutes: minutes, on: day)
    }

    private static func defaultTimes(for slot: ManagerTimeSlot, day: Date, policy: OrgPayrollTimePolicy) -> (start: Date, end: Date) {
        let calendar = OrganizationRulebookContext.calendar
        let base = calendar.startOfDay(for: day)
        // The day and its AM/PM halves come from the canonical script.
        let range = CanonicalBusinessEngine.slotInterval(
            timeSlot: slot.rawValue,
            workStartTime: nil,
            workEndTime: nil,
            day: CanonicalStandardDayInput(policy: policy)
        ) ?? CanonicalMinuteInterval(start: 7 * 60 + 30, end: 16 * 60)
        _ = base
        let start = wallClock(minutes: range.start, on: day)
        let end = wallClock(minutes: range.end, on: day)
        return (start, end)
    }
}

fileprivate struct ManagerSelfBookingJobListView: View {
    let title: String
    let day: Date
    let policy: OrgPayrollTimePolicy
    let targets: [ManagerSelfBookingLocationPickerSheet.BookingTarget]
    /// There are jobs, and the search on the page before finds none of them.
    let noMatches: Bool
    let onBook: (ManagerLocationType, UUID?, String?, ManagerTimeSlot, String?, String?, Double?) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                if noMatches {
                    Text(SelfBookingJobSearch.noMatchesText)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(ProjectWorksRevampColors.muted)
                        .padding(.vertical, 11)
                }
                ForEach(targets) { target in
                    NavigationLink {
                        ManagerSelfBookingEntryView(
                            day: day,
                            policy: policy,
                            target: target,
                            onSave: { slot, customStart, customEnd, overtimeRate in
                                onBook(target.locationType, target.locationId, target.customLocationName, slot, customStart, customEnd, overtimeRate)
                            }
                        )
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(target.title)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(ProjectWorksRevampColors.ink)
                                if let subtitle = target.subtitle, !subtitle.isEmpty {
                                    Text(subtitle)
                                        .font(.system(size: 11))
                                        .foregroundStyle(ProjectWorksRevampColors.muted)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(ProjectWorksRevampColors.muted)
                        }
                        .padding(.vertical, 11)
                        .padding(.horizontal, 12)
                        .background(ProjectWorksRevampColors.surface)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
                        )
                    }
                    .accessibilityIdentifier("managerSelfBookingJobList.row.\(target.id).chevronRight")
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
        }
        .background(ProjectWorksRevampColors.canvas.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Manager booking sheet (confirm or pick location)

struct ManagerBookingSheet: View {
    let date: Date
    let timeSlot: ManagerTimeSlot
    let locationType: ManagerLocationType
    let locationId: UUID?
    let existingBookings: [ManagerSiteBooking]
    let onSave: () -> Void
    let onDelete: () -> Void
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @Environment(\.dismiss) private var dismiss

    private var locationTitle: String {
        if locationType == .office || locationType == .workingFromHome || locationType == .siteSurvey {
            return locationType.displayName
        }
        if locationType == .custom {
            return (existingBookings.first?.customLocationName?.isEmpty == false) ? (existingBookings.first?.customLocationName ?? "Custom") : "Custom"
        }
        guard let id = locationId, let p = projectStore.projects.first(where: { $0.id == id }) else { return "Site" }
        return "\(p.jobNumber) \(p.siteName)"
    }

    /// RULEBOOK 1.20.2 §2 `isSameBookingRequest`: this sheet's request carries no clock times, so a custom-hours
    /// booking with times never counts as "already booked" here.
    private var alreadyBooked: Bool {
        let request = RulebookBookingRequest(
            personId: "me",
            dayKey: OrganizationRulebookContext.dayKey(date),
            timeSlot: timeSlot.rawValue,
            locationType: locationType.rawValue,
            locationId: locationId?.uuidString
        )
        return existingBookings.contains { existing in
            var stored = existing.bookingRequest
            stored.personId = "me"
            stored.customLocationName = nil
            stored.otMultiplierOverride = nil // no rate on this sheet either
            return CanonicalBusinessEngine.isSameBookingRequest(stored, request)
        }
    }

    var body: some View {
        NavigationView {
            VStack(spacing: 20) {
                Text(locationTitle)
                    .font(.title2)
                Text("\(date.formatted(Date.FormatStyle(date: .long, time: .omitted, timeZone: OrganizationRulebookContext.timeZone))) · \(timeSlot.displayName)")
                    .foregroundColor(.secondary)
                if alreadyBooked {
                    Text("You're already booked here for this slot.")
                        .foregroundColor(.secondary)
                    Button("Remove booking", role: .destructive) {
                        onDelete()
                        dismiss()
                    }
                        .accessibilityIdentifier("managerBooking.removeBooking")
                } else {
                    Button("Confirm booking") {
                        onSave()
                        dismiss()
                    }
                    .accessibilityIdentifier("managerBooking.confirmBooking")
                    .buttonStyle(.borderedProminent)
                }
                Spacer()
            }
            .padding()
            .navigationTitle("Book")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("managerBooking.cancel")
                }
            }
        }
    }
}

// MARK: - Operative: read-only week, swipe weeks, Add to Calendar

struct OperativeScheduleContentView: View {
    /// RULEBOOK 1.39.0 §10 (review): the clash markers redraw when an approval, dismissal or accepted clash changes.
    @ObservedObject private var resolutionStore = WarningResolutionStore.shared
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var holidayStore: HolidayStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend

    /// Schedule days are organisation business days (§1).
    private var calendar: Calendar { OrganizationRulebookContext.calendar }
    @State private var weekStart: Date = Date()
    @State private var addToCalendarMessage: String?
    @State private var showingCalendarDestinationPicker = false

    private var currentOperative: Operative? {
        guard let user = userStore.currentUser else { return nil }
        return WorkAccess.signedInOperative(
            email: user.email,
            firstName: user.firstName,
            surname: user.surname,
            operatives: operativeStore.allOperatives
        )
    }

    /// RULEBOOK §1 `organizationWeekDayKeys`: organisation-zone midnight of each day of the organisation week,
    /// Monday to Sunday (never the phone's calendar, guardrail 2).
    private var weekDates: [Date] {
        OrganizationWeekSupport.weekDays(containing: weekStart)
    }

    private var myBookingsThisWeek: [Booking] {
        guard let user = userStore.currentUser else { return [] }
        let ids = WorkAccess.signedInOperativeIds(
            email: user.email,
            firstName: user.firstName,
            surname: user.surname,
            operatives: operativeStore.allOperatives,
            users: userStore.organizationUsers + [user]
        )
        guard !ids.isEmpty else { return [] }
        return bookingStore.bookings.filter { b in
            ids.contains(b.operativeId) &&
            b.occupiesDay &&
            weekDates.contains { calendar.isDate(b.date, inSameDayAs: $0) }
        }
    }

    /// Office / site self-bookings from when this account was a manager or admin (same Firebase Auth uid).
    private var myManagerAttendanceThisWeek: [ManagerSiteBooking] {
        let ids = WorkAccess.signedInAccountIds(
            authUid: firebaseBackend.currentUser?.uid,
            currentUser: userStore.displayUser ?? userStore.currentUser,
            organizationUsers: userStore.organizationUsers
        )
        guard !ids.isEmpty else { return [] }
        return managerScheduleStore.managerSiteBookings.filter { booking in
            ids.contains(booking.userId) &&
            weekDates.contains { calendar.isDate(booking.date, inSameDayAs: $0) }
        }
    }

    private func payrollPolicy(for day: Date) -> OrgPayrollTimePolicy {
        firebaseBackend.payrollPolicy(for: day)
    }

    private func managerSelfBookingTitle(_ b: ManagerSiteBooking) -> String {
        if b.locationType == .office || b.locationType == .workingFromHome || b.locationType == .siteSurvey {
            return b.locationType.displayName
        }
        if b.locationType == .custom {
            return (b.customLocationName?.isEmpty == false) ? (b.customLocationName ?? "Custom") : "Custom"
        }
        if let id = b.locationId,
           let p = projectStore.projects.first(where: { $0.id == id }) ?? projectStore.smallWorks.first(where: { $0.id == id }) {
            return "\(p.jobNumber) \(p.siteName)"
        }
        return "Site"
    }

    /// This account's approved and pending leave (§10: pending is shown, marked as pending).
    private var myHolidays: [HolidayBooking] {
        guard userStore.currentUser != nil else { return [] }
        // RULEBOOK 1.9.0 §10: every id of the account (`leaveRecordsForAccount`), never by name.
        var seen = Set<UUID>()
        return holidayStore.myBookings(
            account: userStore.displayUser ?? userStore.currentUser,
            operatives: operativeStore.allOperatives,
            operativeId: currentOperative?.id
        )
            .filter { seen.insert($0.id).inserted }
            .filter { $0.status == .approved || $0.status == .pending }
    }

    /// The leave record on this day (`leaveRecordDayKeys`), approved before pending.
    private func holiday(on date: Date) -> HolidayBooking? {
        let dayKey = OrganizationRulebookContext.dayKey(date)
        let covering = myHolidays.filter { LeaveRecordDays.covers($0, dayKey: dayKey) }
        return covering.first(where: { $0.status == .approved }) ?? covering.first
    }

    private func holidayCoversDay(_ date: Date) -> Bool {
        holiday(on: date) != nil
    }

    private func approvedHolidayLabel(on date: Date) -> String? {
        guard let leave = holiday(on: date) else { return nil }
        let slot = ManagerScheduleContentView.leaveSlotText(leave.timeSlot, policy: payrollPolicy(for: date))
        return leave.status == .pending ? "Pending Annual Leave - \(slot)" : "Annual Leave - \(slot)"
    }

    private func approvedHolidayTimeSlot(on date: Date) -> HolidayTimeSlot? {
        holiday(on: date)?.timeSlot
    }

    var body: some View {
        VStack(spacing: 0) {
            weekContent
            addToCalendarButton
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onOrganizationDayChange { weekStart = OrganizationDayWatch.shownWeek(weekStart, whenTodayWas: $0) }
        .background(PPColor.page.ignoresSafeArea())
        .alert("Calendar", isPresented: .constant(addToCalendarMessage != nil)) {
            Button("OK") { addToCalendarMessage = nil }
                .accessibilityIdentifier("operativeScheduleContent.ok")
        } message: {
            if let msg = addToCalendarMessage { Text(msg) }
        }
        .sheet(isPresented: $showingCalendarDestinationPicker) {
            let week = calendarWeek
            ScheduleCalendarDestinationPicker(
                events: week?.events ?? [],
                onResult: { addToCalendarMessage = week?.adding(leftOutTo: $0) ?? $0 },
                onDismiss: { showingCalendarDestinationPicker = false }
            )
        }
    }

    /// Sits on the navy header (Daily overview style): round ‹ › buttons either side of the week range.
    private var weekNavigation: some View {
        HStack(alignment: .center, spacing: 10) {
            Button(action: { moveWeek(-1) }) {
                Image(systemName: "chevron.left")
            }
            .accessibilityLabel("Previous week")
            .accessibilityIdentifier("operativeScheduleContent.back")
            .buttonStyle(PPOnNavyCircleButtonStyle())
            VStack(alignment: .leading, spacing: 2) {
                Text(OrganizationWeekSupport.isThisWeek(weekStart) ? "This week" : "Week")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(PPColor.onNavySecondary)
                Text(weekRangeText)
                    .font(.system(.title2, design: .rounded))
                    .fontWeight(.bold)
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: { moveWeek(1) }) {
                Image(systemName: "chevron.right")
            }
            .accessibilityLabel("Next week")
            .accessibilityIdentifier("operativeScheduleContent.chevronRight")
            .buttonStyle(PPOnNavyCircleButtonStyle())
        }
    }

    private var weekRangeText: String {
        guard let start = weekDates.first, let end = weekDates.last else { return "" }
        let f = OrganizationWeekSupport.formatter("d MMM")
        return "\(f.string(from: start)) – \(f.string(from: end))"
    }

    private func moveWeek(_ delta: Int) {
        let newStart = OrganizationWeekSupport.shiftedWeekStart(from: weekStart, by: delta)
        weekStart = newStart
        guard firebaseBackend.noteScheduleNeedsDate(newStart) else { return }
        bookingStore.loadData()
        managerScheduleStore.loadData(force: true)
    }

    private var weekContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                operativeNavyHeader

                LazyVStack(alignment: .leading, spacing: 22) {
                    ForEach(weekDates, id: \.self) { date in
                        dayRow(date: date)
                    }
                }
                .padding(.top, 20)
                .padding(.bottom, 20)
                .ppContentSheet()
            }
        }
    }

    /// Navy header (Daily overview style): week navigator, then the week's numbers from the rows already loaded.
    private var operativeNavyHeader: some View {
        let bookings = myBookingsThisWeek
        let attendance = myManagerAttendanceThisWeek
        let bookingCount = bookings.count + attendance.count
        let daysBooked = weekDates.filter { date in
            bookings.contains { calendar.isDate($0.date, inSameDayAs: date) } ||
                attendance.contains { calendar.isDate($0.date, inSameDayAs: date) }
        }.count
        let leaveDays = weekDates.filter { holiday(on: $0)?.status == .approved }.count
        return VStack(alignment: .leading, spacing: 0) {
            weekNavigation

            HStack(alignment: .top, spacing: 12) {
                PPStat(value: "\(daysBooked)/\(weekDates.count)", label: "Days booked")
                PPStatDivider()
                PPStat(value: "\(bookingCount)", label: bookingCount == 1 ? "Booking" : "Bookings")
                PPStatDivider()
                PPStat(value: "\(leaveDays)", label: leaveDays == 1 ? "Day on leave" : "Days on leave")
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, 18)
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 12)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    private func dayRow(date: Date) -> some View {
        let policy = firebaseBackend.payrollPolicy(for: date)
        let dayBookings = myBookingsThisWeek.filter { calendar.isDate($0.date, inSameDayAs: date) }
        let dayManagerBookings = myManagerAttendanceThisWeek.filter { calendar.isDate($0.date, inSameDayAs: date) }
        // Review (11 Nov): every booking of the viewer loaded for the week, as web passes them, so a night shift that
        // runs into the next morning is a clash on both rows.
        let clashMarkers = myScheduleClashMarkerMap(
            manager: myManagerAttendanceThisWeek,
            operative: myBookingsThisWeek,
            userStore: userStore,
            operativeStore: operativeStore,
            organizationSettings: firebaseBackend.currentOrganization?.settings,
            resolutionStore: resolutionStore,
            fallbackPolicy: policy,
            placeLabel: { b in (projectStore.projects.first(where: { $0.id == b.projectId }) ?? projectStore.smallWorks.first(where: { $0.id == b.projectId })).map { "\($0.jobNumber) \($0.siteName)" } ?? "Scheduled work" },
            managerPlaceLabel: { managerSelfBookingTitle($0) }
        )
        let isOnHoliday = holidayCoversDay(date)
        let annualLeaveLabel = approvedHolidayLabel(on: date)
        let annualLeaveSlotForDay = approvedHolidayTimeSlot(on: date)
        let f = DateFormatter()
        f.timeZone = calendar.timeZone
        f.dateFormat = "EEEE, d MMM"
        let weekdayFormatter = DateFormatter()
        weekdayFormatter.timeZone = calendar.timeZone
        weekdayFormatter.dateFormat = "EEE"
        let isToday = calendar.isDate(date, inSameDayAs: Date())
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                PPCalendarStub(
                    weekday: weekdayFormatter.string(from: date),
                    day: "\(calendar.component(.day, from: date))"
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.string(from: date))
                        .font(.headline)
                        .foregroundStyle(.primary)
                    if isToday {
                        Text("Today")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(PPColor.brand)
                    }
                }
                Spacer(minLength: 0)
            }
            if isOnHoliday {
                HStack(spacing: 13) {
                    PPIconTile(symbol: "sun.max.fill", family: .trade, size: PPMetrics.menuIcon)
                    Text(holiday(on: date)?.status == .pending ? "Pending Annual Leave" : "Annual Leave")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .myScheduleCard(cornerRadius: PPMetrics.rowCardRadius)
            }
            if dayBookings.isEmpty && dayManagerBookings.isEmpty && !isOnHoliday {
                Text("No bookings")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .myScheduleCard(cornerRadius: PPMetrics.rowCardRadius)
            } else {
                if !dayBookings.isEmpty || !dayManagerBookings.isEmpty {
                    MyScheduleTodaysHoursCard(
                        day: date,
                        policy: policy,
                        segments: mergedDaySegments(manager: dayManagerBookings, operative: dayBookings, day: date, policy: policy),
                        workIntervals: ScheduleHoursTimelineSupport.workIntervals(
                            manager: dayManagerBookings,
                            operative: dayBookings,
                            policy: policy
                        ),
                        annualLeaveLabel: annualLeaveLabel,
                        annualLeaveTimeSlot: annualLeaveSlotForDay
                    )
                }
                if !dayManagerBookings.isEmpty {
                    MyScheduleCaption(text: "Your attendance")
                        .padding(.top, 4)
                }
                ForEach(dayManagerBookings) { b in
                    let title = managerSelfBookingTitle(b)
                    MyScheduleBookingStripeRow(
                        family: myScheduleLocationFamily(b.locationType),
                        symbol: myScheduleLocationSymbol(b.locationType),
                        title: title,
                        subtitle: managerBookingClockSubtitle(b, day: date, policy: policy),
                        otChip: managerBookingOtChipText(b, policy: policy),
                        showActions: false,
                        pendingSyncEntityId: b.id.uuidString,
                        clashMarker: clashMarkers[b.id.uuidString]
                    )
                }
                if !dayBookings.isEmpty {
                    if !dayManagerBookings.isEmpty {
                        MyScheduleCaption(text: "On-site bookings")
                            .padding(.top, 6)
                    }
                    ForEach(dayBookings) { b in
                        let project = projectStore.projects.first(where: { $0.id == b.projectId }) ??
                            projectStore.smallWorks.first(where: { $0.id == b.projectId })
                        let title = project.map { "\($0.jobNumber) \($0.siteName)" } ?? "Scheduled work"
                        MyScheduleBookingStripeRow(
                            family: .sites,
                            symbol: "hammer.fill",
                            title: title,
                            subtitle: operativeBookingClockSubtitle(b, day: date, policy: policy),
                            otChip: operativeBookingOtChipText(b, policy: policy),
                            showActions: false,
                            pendingSyncEntityId: b.id.uuidString,
                            clashMarker: clashMarkers[b.id.uuidString],
                            note: b.noteForPerson
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// RULEBOOK 1.153.0 §10 `scheduleCalendarEvents` over the week's bookings shown here.
    private var calendarWeek: ScheduleCalendarWeek? {
        ScheduleCalendarInput.week(
            bookings: myBookingsThisWeek,
            managerBookings: myManagerAttendanceThisWeek,
            jobs: projectStore.projects + projectStore.smallWorks
        )
    }

    private var addToCalendarButton: some View {
        Button {
            if let message = ScheduleCalendarWeek.nothingToAddMessage(calendarWeek) {
                addToCalendarMessage = message
            } else {
                showingCalendarDestinationPicker = true
            }
        } label: {
            Label("Add this week to Calendar", systemImage: "calendar.badge.plus")
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
        }
        .accessibilityIdentifier("operativeScheduleContent.noBookingsThisWeekToAdd")
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.roundedRectangle(radius: PPMetrics.rowCardRadius))
        .tint(PPColor.brand)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }
}

/// The kind of job a list on "Book yourself in" holds, by the prefix of its ids.
enum ManagerSelfBookingTargetKind {
    /// "project", "managed-project", "small", "managed-small".
    static func locationType(forTargetPrefix prefix: String) -> ManagerLocationType {
        prefix == "project" || prefix.hasSuffix("-project") ? .project : .smallWork
    }
}
