//
//  BookingHoursEditSheet.swift
//  Project Planner
//
//  Shared edit-booking UI (daily overview, project schedule, schedule operative).
//

import SwiftUI
import UIKit

// MARK: - Time helpers

enum BookingHMTimePickerSupport {
    static let minuteChoices = [0, 15, 30, 45]
    static let hourRange = 0...23
    static let dayMinutes = 24 * 60

    static func format(hour: Int, minute: Int) -> String {
        String(format: "%02d:%02d", hour, minute)
    }

    static func minutes(hour: Int, minute: Int) -> Int {
        hour * 60 + minute
    }

    /// The clock time exactly as stored, on a quarter hour or not (24:00 for a booking up to midnight); nil when it is
    /// missing or unreadable. `bookingClock` reads the older forms ("7:30 AM").
    static func clock(_ stored: String) -> (hour: Int, minute: Int)? {
        let text = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if text == "24:00" { return (24, 0) }
        let minutes = ManagerScheduleInterval.parseMinutes(text)
            ?? (CanonicalBusinessEngine.callJSON("bookingClock", arguments: [text]) as? String).flatMap(ManagerScheduleInterval.parseMinutes)
        return minutes.map { ($0 / 60, $0 % 60) }
    }

    /// A start and a finish exactly as stored; 08:00 / 16:30 (`bookingWheelTimes`) only where there is no time.
    static func clocks(start: String, end: String) -> (start: (hour: Int, minute: Int), end: (hour: Int, minute: Int)) {
        (clock(start) ?? (8, 0), clock(end) ?? (16, 30))
    }

    /// RULEBOOK §37 `bookingWheelTimes`: the row the quarter-hour wheels show for a time, the nearest quarter hour to it.
    /// Drawing only: a wheel nobody touches keeps the stored time.
    static func onWheel(hour: Int, minute: Int) -> (hour: Int, minute: Int) {
        let row = BookLabourClockWheels.nearestRow(minutes(hour: hour, minute: minute))
        return (row / 60, row % 60)
    }

    static func roundDateToQuarterHour(_ date: Date, calendar: Calendar = OrganizationRulebookContext.calendar) -> Date {
        let hour = calendar.component(.hour, from: date)
        let minute = calendar.component(.minute, from: date)
        let rounded = minuteChoices.min(by: { abs($0 - minute) < abs($1 - minute) }) ?? 0
        return calendar.date(bySettingHour: hour, minute: rounded, second: 0, of: date) ?? date
    }
}

struct BookingEditHoursBreakdown {
    let totalHours: Double
    let standardRateHours: Double
    let overtimeHours: Double
    let overtimeMultiplier: Double
    let breakDeductionHours: Double
    let showsBreakLine: Bool
    /// RULEBOOK 1.20.4 `multipliedHoursText` over `payrollMultipliedHours`: "2h × 1.5 = 3h", or with an unpaid break in
    /// the multiplied hours "6.5h × 2 − 0.5h break = 12.5h". Empty when no hours are at a multiplier.
    let overtimeText: String
    /// The `payrollHoursResult` these figures were read from (standard hours, `multipliedHours`, unpaid break), so the
    /// Edit booking header binds to the rulebook's own values. Display only.
    let result: PayrollHoursResult

    static func compute(
        booking: Booking,
        policy: OrgPayrollTimePolicy,
        day: Date,
        breakIncluded: Bool
    ) -> BookingEditHoursBreakdown {
        var probe = booking
        probe.isBreakRemoved = !breakIncluded
        let total = probe.paidBookedHours(policy: policy)
        let result = PayrollHoursEngine.compute(booking: probe, day: day, policy: policy)
        let standardRate = result.segments
            .filter { $0.kind == .standardWindow }
            .reduce(0.0) { $0 + $1.paidHours }
        let ot = max(0, result.segments
            .filter { $0.kind == .outsideWindow || $0.kind == .allHoursMultiplier }
            .reduce(0.0) { $0 + $1.baseHours })
        // RULEBOOK 1.19.0: the break exactly as pay takes it (`payrollHoursResult.unpaidBreakHours`) — weekdays and,
        // when that day's break is unpaid, Saturday / Sunday — never a Swift weekday check.
        let breakH = breakIncluded ? result.unpaidBreakHours : 0
        let timeline = PayrollTimePolicyCatalog.timelinePolicy(for: day, policy: policy)
        let otMult = timeline.allHoursAtMultiplier
            ? timeline.outsideMultiplier
            : probe.effectiveWeekdayOtMultiplier(policy: policy)
        return BookingEditHoursBreakdown(
            totalHours: total,
            standardRateHours: standardRate,
            overtimeHours: ot,
            overtimeMultiplier: otMult,
            breakDeductionHours: breakH,
            showsBreakLine: breakH > 0.05,
            overtimeText: result.multipliedHours?.text ?? "",
            result: result
        )
    }
}

// MARK: - Overtime rate on a create screen (RULEBOOK 1.32.0 §25, decision A)

/// "Overtime rate" on a custom-hours create screen that is not `OperativeCustomHoursSheet` (My Schedule), as web
/// `CreateOvertimeRateField`: the options of `overtimeRateCreateControl` for `day`, shown pre-filled with the
/// organisation's rate (`prefill`). `rate` nil means "left at the organisation's rate"; a pick equal to it is nil again
/// (`overtimeMultiplierCreateFields`). The save stores it per day through `createOtMultiplierOverride`.
struct BookingCreateOvertimeRateField: View {
    let day: Date
    @Binding var rate: Double?

    var body: some View {
        if let control = CanonicalBusinessEngine.overtimeRateCreateControl(on: day) {
            Picker("Overtime rate", selection: Binding<Double>(
                get: { rate ?? control.prefill },
                set: { next in
                    rate = CanonicalBusinessEngine.overtimeMultiplierCreateFields(
                        chosen: next,
                        organizationMultiplier: control.organizationMultiplier
                    )
                }
            )) {
                ForEach(control.options) { option in
                    Text(option.label).tag(option.value)
                }
            }
            .accessibilityIdentifier("bookingCreate.overtimeRate")
        }
    }
}

// MARK: - Timeline (00–24 axis)

private struct BookingTimelineSegment: Identifiable {
    enum Kind { case standard, overtime }
    let id = UUID()
    let kind: Kind
    let startMinute: Int
    let endMinute: Int

    var duration: Int { max(0, endMinute - startMinute) }
}

private enum BookingHoursTimelineLayout {
    static let axisStart = 0
    static let axisEnd = BookingHMTimePickerSupport.dayMinutes

    static func fraction(_ minutes: Int) -> CGFloat {
        let span = CGFloat(axisEnd - axisStart)
        guard span > 0 else { return 0 }
        return CGFloat(minutes - axisStart) / span
    }

    static func segments(
        policy: OrgPayrollTimePolicy,
        day: Date,
        startMinutes: Int,
        endMinutes: Int
    ) -> [BookingTimelineSegment] {
        guard endMinutes > startMinutes else { return [] }
        let timeline = PayrollTimePolicyCatalog.timelinePolicy(for: day, policy: policy)
        if timeline.allHoursAtMultiplier {
            return [BookingTimelineSegment(kind: .overtime, startMinute: startMinutes, endMinute: endMinutes)]
        }
        guard let ds = timeline.standardWindowStartMinutes,
              let de = timeline.standardWindowEndMinutes,
              de > ds else {
            return [BookingTimelineSegment(kind: .standard, startMinute: startMinutes, endMinute: endMinutes)]
        }
        var out: [BookingTimelineSegment] = []
        if startMinutes < ds {
            out.append(BookingTimelineSegment(kind: .overtime, startMinute: startMinutes, endMinute: min(endMinutes, ds)))
        }
        let stdLo = max(startMinutes, ds)
        let stdHi = min(endMinutes, de)
        if stdHi > stdLo {
            out.append(BookingTimelineSegment(kind: .standard, startMinute: stdLo, endMinute: stdHi))
        }
        if endMinutes > de {
            out.append(BookingTimelineSegment(kind: .overtime, startMinute: max(startMinutes, de), endMinute: endMinutes))
        }
        return out
    }

    static func breakStripeRange(
        policy: OrgPayrollTimePolicy,
        day: Date,
        startMinutes: Int,
        endMinutes: Int,
        breakIncluded: Bool
    ) -> (Int, Int)? {
        ScheduleHoursTimelineSupport.breakRange(
            policy: policy,
            day: day,
            workStart: startMinutes,
            workEnd: endMinutes,
            breakIncluded: breakIncluded
        )
    }
}

private struct BookingHoursTimelineBar: View {
    let policy: OrgPayrollTimePolicy
    let referenceDay: Date
    let startMinutes: Int
    let endMinutes: Int
    let breakIncluded: Bool
    let forceSolidBlue: Bool

    private var timeline: PayrollTimePolicyCatalog.DayTimelinePolicy {
        PayrollTimePolicyCatalog.timelinePolicy(for: referenceDay, policy: policy)
    }

    private var segments: [BookingTimelineSegment] {
        if forceSolidBlue {
            return [BookingTimelineSegment(kind: .standard, startMinute: startMinutes, endMinute: endMinutes)]
        }
        return BookingHoursTimelineLayout.segments(
            policy: policy,
            day: referenceDay,
            startMinutes: startMinutes,
            endMinutes: endMinutes
        )
    }

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(ProjectWorksRevampColors.grayTint)

                    if !timeline.allHoursAtMultiplier,
                       let ds = timeline.standardWindowStartMinutes,
                       let de = timeline.standardWindowEndMinutes, de > ds {
                        let l = BookingHoursTimelineLayout.fraction(ds)
                        let ww = BookingHoursTimelineLayout.fraction(de) - l
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.white.opacity(0.45))
                            .frame(width: max(0, ww * w), height: h)
                            .offset(x: l * w)
                    }

                    ForEach(segments) { seg in
                        let left = BookingHoursTimelineLayout.fraction(seg.startMinute)
                        let width = BookingHoursTimelineLayout.fraction(seg.endMinute) - left
                        let barW = max(2, width * w)
                        ZStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(segmentFill(seg.kind))
                            if !forceSolidBlue, seg.kind == .overtime, barW > 22 {
                                Text("OT")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(ProjectWorksRevampColors.upcomingAmber)
                                    .padding(.leading, 5)
                            } else if !forceSolidBlue, seg.kind == .standard, barW > 44 {
                                Text("Standard")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.white)
                                    .padding(.leading, 6)
                            }
                        }
                        .frame(width: barW, height: h)
                        .offset(x: left * w)
                    }

                    if let br = BookingHoursTimelineLayout.breakStripeRange(
                        policy: policy,
                        day: referenceDay,
                        startMinutes: startMinutes,
                        endMinutes: endMinutes,
                        breakIncluded: breakIncluded
                    ) {
                        let bl = BookingHoursTimelineLayout.fraction(br.0)
                        let bw = BookingHoursTimelineLayout.fraction(br.1) - bl
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color.white.opacity(0.55), Color.white.opacity(0.2)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: max(2, bw * w), height: h)
                            .offset(x: bl * w)
                    }
                }
            }
            .frame(height: 28)

            HStack {
                ForEach([0, 6, 12, 18, 24], id: \.self) { label in
                    Text(label == 24 ? "24" : String(format: "%02d", label))
                        .font(.system(size: 9))
                        .foregroundStyle(ProjectWorksRevampColors.muted)
                    if label != 24 { Spacer(minLength: 0) }
                }
            }
        }
    }

    private func segmentFill(_ kind: BookingTimelineSegment.Kind) -> LinearGradient {
        switch kind {
        case .standard:
            return LinearGradient(
                colors: [ProjectWorksRevampColors.blue, ProjectWorksRevampColors.blueLight],
                startPoint: .leading,
                endPoint: .trailing
            )
        case .overtime:
            return LinearGradient(
                colors: [
                    ProjectWorksRevampColors.amberTint,
                    ProjectWorksRevampColors.amberTintStrong,
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
        }
    }
}

// MARK: - Wheel time picker

/// UIKit wheel so a finger on the time does not scroll the page, and Save reads the row on screen.
private struct QuarterHourWheel: UIViewRepresentable {
    @Binding var selection: Int
    let values: [Int]

    func makeCoordinator() -> Coordinator {
        Coordinator(values: values)
    }

    func makeUIView(context: Context) -> WheelHost {
        let host = WheelHost()
        host.picker.dataSource = context.coordinator
        host.picker.delegate = context.coordinator
        context.coordinator.picker = host.picker
        host.picker.onVisibleRow = { [weak coordinator = context.coordinator] row in
            coordinator?.publish(row: row)
        }
        return host
    }

    func updateUIView(_ host: WheelHost, context: Context) {
        context.coordinator.values = values
        context.coordinator.selection = $selection
        defer { context.coordinator.acceptsLiveChanges = true }
        guard !host.isUserSpinning, let idx = values.firstIndex(of: selection) else { return }
        if host.picker.selectedRow(inComponent: 0) != idx {
            host.picker.suppressVisibleRowCallback = true
            host.picker.selectRow(idx, inComponent: 0, animated: false)
            host.picker.suppressVisibleRowCallback = false
        }
    }

    final class Coordinator: NSObject, UIPickerViewDataSource, UIPickerViewDelegate {
        var values: [Int]
        var selection: Binding<Int>?
        weak var picker: LiveQuarterPicker?
        /// False until `updateUIView` has applied the bound row, so the first layout cannot publish row 0.
        var acceptsLiveChanges = false
        private var lastPublished: Int?

        init(values: [Int]) {
            self.values = values
        }

        func publish(row: Int) {
            guard acceptsLiveChanges else { return }
            guard values.indices.contains(row) else { return }
            let next = values[row]
            guard lastPublished != next else { return }
            lastPublished = next
            if selection?.wrappedValue != next {
                selection?.wrappedValue = next
            }
        }

        func numberOfComponents(in pickerView: UIPickerView) -> Int { 1 }

        func pickerView(_ pickerView: UIPickerView, numberOfRowsInComponent component: Int) -> Int {
            values.count
        }

        func pickerView(_ pickerView: UIPickerView, titleForRow row: Int, forComponent component: Int) -> String? {
            guard values.indices.contains(row) else { return nil }
            return String(format: "%02d", values[row])
        }

        func pickerView(_ pickerView: UIPickerView, rowHeightForComponent component: Int) -> CGFloat { 28 }

        /// The whole wheel is the row, so a narrow minutes column (00 / 15 / 30 / 45) is never cut to "…".
        func pickerView(_ pickerView: UIPickerView, widthForComponent component: Int) -> CGFloat {
            max(pickerView.bounds.width, 40)
        }

        /// A label that shrinks to fit instead of the system title, which truncates in a 56pt column.
        func pickerView(_ pickerView: UIPickerView, viewForRow row: Int, forComponent component: Int, reusing view: UIView?) -> UIView {
            let label = (view as? UILabel) ?? UILabel()
            label.text = values.indices.contains(row) ? String(format: "%02d", values[row]) : nil
            label.font = .monospacedDigitSystemFont(ofSize: 20, weight: .regular)
            label.textAlignment = .center
            label.adjustsFontSizeToFitWidth = true
            label.minimumScaleFactor = 0.6
            label.lineBreakMode = .byClipping
            return label
        }

        func pickerView(_ pickerView: UIPickerView, didSelectRow row: Int, inComponent component: Int) {
            publish(row: row)
        }
    }
}

private final class LiveQuarterPicker: UIPickerView {
    var onVisibleRow: ((Int) -> Void)?
    /// True while SwiftUI calls `selectRow` so that layout does not write `@State` during the update.
    var suppressVisibleRowCallback = false

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !suppressVisibleRowCallback else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.onVisibleRow?(self.selectedRow(inComponent: 0))
        }
    }
}

private final class WheelHost: UIView, UIGestureRecognizerDelegate {
    let picker = LiveQuarterPicker()
    var isUserSpinning = false
    private weak var pageScroll: UIScrollView?

    override init(frame: CGRect) {
        super.init(frame: frame)
        picker.translatesAutoresizingMaskIntoConstraints = false
        addSubview(picker)
        NSLayoutConstraint.activate([
            picker.leadingAnchor.constraint(equalTo: leadingAnchor),
            picker.trailingAnchor.constraint(equalTo: trailingAnchor),
            picker.topAnchor.constraint(equalTo: topAnchor),
            picker.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        let pan = UIPanGestureRecognizer(target: self, action: #selector(holdPageScroll))
        pan.delegate = self
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { return nil }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    @objc private func holdPageScroll(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began, .changed:
            isUserSpinning = true
            pageScroll?.isScrollEnabled = false
        default:
            isUserSpinning = false
            pageScroll?.isScrollEnabled = true
            picker.onVisibleRow?(picker.selectedRow(inComponent: 0))
        }
    }

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        var view = superview
        while let current = view {
            if let scroll = current as? UIScrollView {
                pageScroll = scroll
                break
            }
            view = current.superview
        }
    }
}

private struct BookingHMTimePickerColumn: View {
    let title: String
    @Binding var hour: Int
    @Binding var minute: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 9))
                .foregroundStyle(ProjectWorksRevampColors.muted)
            HStack(spacing: 2) {
                QuarterHourWheel(selection: $hour, values: Array(BookingHMTimePickerSupport.hourRange))
                    .accessibilityIdentifier("bookingHMTimePickerColumn.picker")
                    .frame(maxWidth: .infinity)

                Text(":")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.ink)

                QuarterHourWheel(selection: $minute, values: BookingHMTimePickerSupport.minuteChoices)
                    .accessibilityIdentifier("bookingHMTimePickerColumn.picker2")
                    .frame(width: 64)
            }
            .frame(height: 100)
        }
        .frame(maxWidth: .infinity)
        .padding(10)
        .background(ProjectWorksRevampColors.canvas)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - Main sheet

/// The start and finish on the wheels of `OperativeCustomHoursSheet`.
nonisolated struct BookingWheelTimesOnScreen: Equatable, Sendable {
    let startHour: Int
    let startMinute: Int
    let endHour: Int
    let endMinute: Int

    /// A slot chip was picked: what the wheels show then (nil: they stay as they are) and the times kept behind Custom.
    /// `named` holds a named slot's own times.
    static func afterPicking(
        _ slot: TimeSlot,
        from current: TimeSlot,
        onScreen: BookingWheelTimesOnScreen,
        kept: BookingWheelTimesOnScreen?,
        named: BookingWheelTimesOnScreen
    ) -> (shown: BookingWheelTimesOnScreen?, kept: BookingWheelTimesOnScreen?) {
        let nowKept = current == .customHours ? onScreen : kept
        guard slot == .customHours else { return (shown: named, kept: nowKept) }
        return (shown: current == .customHours ? nil : nowKept, kept: nowKept)
    }
}

struct OperativeCustomHoursSheet: View {
    let policy: OrgPayrollTimePolicy
    let referenceDay: Date
    /// The day as the caller passed it (an organisation-zone midnight), for the rulebook's day key. `referenceDay` is
    /// the device-calendar start of day the timeline drawing uses.
    private let rulebookDay: Date
    /// Every day this one pair of times is booked on, for the weekend notes (`weekendBookingNotes`, 1.17.0). Defaults
    /// to the reference day alone.
    private let noteDays: [Date]
    var title: String
    var subtitle: String?
    var headerName: String?
    var headerInitials: String?
    var allowsOtMultiplierOverride: Bool
    /// RULEBOOK 1.32.0 §25 (decision A): this sheet creates a booking, so the rate is always on screen pre-filled with
    /// the organisation's rate for the day (`overtimeRateCreateControl`), and a pick equal to it is kept as "the
    /// organisation's" (`overtimeMultiplierCreateFields`). The caller still stores the rate per booked day through
    /// `CanonicalBusinessEngine.createOtMultiplierOverride`.
    var createsBooking: Bool
    var showsBreakControls: Bool
    var showsBreakdown: Bool
    var showsFooterNote: Bool
    /// Shows "This user is PAYE and is not paid hourly." while keeping the break and overtime controls (a PAYE
    /// operative's booking still has hours, a break and an overtime rate). Only the caller knows it
    /// (`bookingPersonIsPayeOnDay`): a sheet without break controls is a sub contractor's or an overtime line's.
    var showsPayeNote: Bool
    var forceSolidBlueTimeline: Bool
    /// When false, content is shown in the parent `NavigationStack` (avoids nested covers).
    var embedsNavigation: Bool
    /// 1.33.1 (owner): the start and finish wheels sit open side by side in the sheet (edit a booking from Scheduling:
    /// scroll the times, press Save). Off: the Start / End tiles open one wheel at a time, as before. Display only.
    var showsInlineWheels: Bool
    let initialChoice: OperativeDayBookingChoice?
    let onSave: (String, String, Bool, Double?) -> Void
    let onCancel: () -> Void
    /// Set when this sheet is editing a booking that already exists. Create flows leave it nil.
    var onDelete: (() -> Void)?
    /// When set, Delete is shown but disabled with this reason (RULEBOOK §2: deleting a booking is online only,
    /// `OfflinePolicy.onlineOnlyMessage`).
    var deleteDisabledReason: String?
    /// RULEBOOK 1.46.0 (timesheet Edit hours only): the booking's revised amount at the times on screen
    /// (`revisedPayrollLineAmounts`), shown under the hours; nil when the times cannot be priced. Set with
    /// `withAmountPreview`. Display only.
    var amountPreview: ((_ start: String, _ end: String, _ breakRemoved: Bool, _ otMultiplier: Double?) -> String?)? = nil
    /// RULEBOOK 1.46.0 (timesheet Edit hours only): a finish before the start is an overnight booking, which the rulebook
    /// prices (`revisedPayrollLineAmounts`). The sheet then refuses only what `revisedPayrollLineTimesError` refuses
    /// (blank or equal times). Off for every booking flow, which keep their own rule. Set with `withAmountPreview`.
    var allowsOvernight: Bool = false
    /// RULEBOOK 1.72.0 §8: the Save button's title and the note above it on a timesheet reviewer's ⚙ ("Save to booking",
    /// `TIMESHEET_REVIEW_EDIT_BOOKING_NOTE`). Nil elsewhere (the usual title, no note).
    var saveTitleOverride: String? = nil
    var saveNote: String? = nil
    /// Save writes to the stored booking itself, so an AM or PM whose times nobody changed stays that half
    /// (`untouchedHalf`). Set with `withSaveToBooking`.
    var keepsUntouchedHalf: Bool = false
    /// Owner 23 Nov ("Full day can't be chosen when editing a booking"): the slot the edited booking stores. Set with
    /// `withSlotChoice`; the sheet then shows the slots `CanonicalBusinessEngine.slotOffered` allows on the day (Full day
    /// and Custom Monday–Friday, Custom on Saturday and Sunday, a stored AM / PM keeps its own) and saves a named slot
    /// through `onSaveNamedSlot`. Nil (every create flow, timesheet Edit hours): no slot chips, as before.
    var editingStoredSlot: TimeSlot? = nil
    /// Save with a named slot chosen (Full day, or the stored AM / PM): the slot, `isBreakRemoved` and the rate.
    var onSaveNamedSlot: ((_ slot: TimeSlot, _ isBreakRemoved: Bool, _ otMultiplier: Double?) -> Void)? = nil
    /// Point 168: "Move to another job" on Daily Overview's Edit booking (`withJobMove`). Nil elsewhere.
    var jobMove: BookingJobMoveCard? = nil
    /// The page's own save is running (`withSaving`): Save waits for its answer. False where Save closes the sheet.
    var isSaving: Bool = false
    /// The slot chip picked on screen; nil until one is tapped (the stored slot then shows).
    @State private var pickedSlot: TimeSlot? = nil
    /// The times under Custom when another chip was picked, put back when Custom is picked again (RULEBOOK §4.3: picking a
    /// chip never alters the times kept behind it).
    @State private var keptCustomTimes: BookingWheelTimesOnScreen? = nil

    @State private var startHour: Int
    @State private var startMinute: Int
    @State private var endHour: Int
    @State private var endMinute: Int
    @State private var lastValidStartHour: Int
    @State private var lastValidStartMinute: Int
    @State private var lastValidEndHour: Int
    @State private var lastValidEndMinute: Int
    @State private var breakIncluded: Bool
    /// RULEBOOK 1.29.0 §25: the booking's own overtime rate (`otMultiplierOverride`); nil = the organisation's.
    @State private var otRate: Double?
    /// The rate the sheet opened with, so an untouched older rate outside the 1–3 steps is never refused or rewritten.
    private let initialOtRate: Double?
    /// The start and finish the sheet opened on.
    private let openedTimes: (start: String, end: String)
    @State private var errorMessage: String?
    @State private var timeValidationBanner: String?
    @State private var bannerDismissTask: Task<Void, Never>?
    @State private var confirmDelete = false
    /// RULEBOOK 1.19.0 §4.3 `unpaidBreakAppliesOnDay`: any booked day takes an unpaid break off (Mon–Fri the organisation
    /// break, Saturday / Sunday that day's own). The "Unpaid break" toggle and `customHoursBreakWarning` only then.
    private let breakApplies: Bool
    /// That day's break length in minutes (`payrollBreakOnDay`), for the toggle's caption.
    private let dayBreakMinutes: Int
    /// `customHoursBreakWarning` (RULEBOOK 1.13.0 §8): shown before saving hours that cover the unpaid break.
    @State private var breakWarningMessage: String?
    /// The selection holds a Saturday or Sunday (`isWeekendDayKey`): the figures then stay out of the navy header, as
    /// before 1.62.0. Worked out when the times change, never per redraw.
    @State private var selectionHasWeekend = false
    /// RULEBOOK 1.62.0 §4.3 `bookingHoursBreakdownDays` for `noteDays` at the times on screen ("How the hours add up").
    /// Worked out when the times, break or rate change, never per redraw.
    @State private var hoursBreakdown: RulebookHoursBreakdown?
    /// Which time tile has its wheel open (none until a tile is tapped).
    @State private var expandedTimeField: TimeField? = nil
    @State private var showingRateSheet = false
    /// The Unpaid break warning button pressed; run once that sheet has gone.
    @State private var breakWarningChoice: BreakWarningChoice? = nil
    /// Per-rate figures from re-running the probe at each offered rate (`refreshRateFigures`), keyed by rate
    /// (nil = the organisation's).
    @State private var rateFigures: [Double?: OvertimeRateFigure] = [:]

    init(
        policy callerPolicy: OrgPayrollTimePolicy,
        referenceDay: Date = Date(),
        noteDays: [Date]? = nil,
        title: String = "Edit booking",
        subtitle: String? = nil,
        headerName: String? = nil,
        headerInitials: String? = nil,
        allowsOtMultiplierOverride: Bool = false,
        createsBooking: Bool = false,
        showsBreakControls: Bool = true,
        showsBreakdown: Bool = true,
        showsFooterNote: Bool = true,
        showsPayeNote: Bool = false,
        forceSolidBlueTimeline: Bool = false,
        embedsNavigation: Bool = true,
        showsInlineWheels: Bool = false,
        initialChoice: OperativeDayBookingChoice?,
        onSave: @escaping (String, String, Bool, Double?) -> Void,
        onCancel: @escaping () -> Void,
        onDelete: (() -> Void)? = nil,
        deleteDisabledReason: String? = nil
    ) {
        // RULEBOOK 1.19.0 §4.3: the working hours in effect on the booking day (history first), whatever policy the
        // caller had at hand; `policy` is the fallback before an organisation is loaded.
        let policy = CanonicalBusinessEngine.payrollPolicyInEffect(on: referenceDay, fallback: callerPolicy)
        self.policy = policy
        self.referenceDay = OrganizationRulebookContext.calendar.startOfDay(for: referenceDay)
        self.rulebookDay = referenceDay
        if let noteDays, !noteDays.isEmpty {
            self.noteDays = noteDays
        } else {
            self.noteDays = [referenceDay]
        }
        self.title = title
        self.subtitle = subtitle
        self.headerName = headerName
        self.headerInitials = headerInitials
        self.allowsOtMultiplierOverride = allowsOtMultiplierOverride
        self.createsBooking = createsBooking
        self.showsBreakControls = showsBreakControls
        self.showsBreakdown = showsBreakdown
        self.showsFooterNote = showsFooterNote
        self.showsPayeNote = showsPayeNote
        self.forceSolidBlueTimeline = forceSolidBlueTimeline
        self.embedsNavigation = embedsNavigation
        self.showsInlineWheels = showsInlineWheels
        self.initialChoice = initialChoice
        self.onSave = onSave
        self.onCancel = onCancel
        self.onDelete = onDelete
        self.deleteDisabledReason = deleteDisabledReason

        let bookedDays = (noteDays?.isEmpty == false ? noteDays : nil) ?? [referenceDay]
        let applies = bookedDays.contains { day in
            CanonicalBusinessEngine.unpaidBreakAppliesOnDay(
                policy: CanonicalBusinessEngine.payrollPolicyInEffect(on: day, fallback: policy),
                dayKey: CanonicalBusinessEngine.bookingDayKey(day)
            )
        }
        self.breakApplies = applies
        self.dayBreakMinutes = CanonicalBusinessEngine.payrollBreakOnDay(
            policy: policy,
            dayKey: CanonicalBusinessEngine.bookingDayKey(referenceDay)
        )?.minutes ?? policy.unpaidBreakMinutes

        let ic = initialChoice
        let included: Bool
        var otm: Double? = nil
        let opening = Self.openingHoursAndMinutes(policy: policy, referenceDay: referenceDay, noteDays: noteDays, initialChoice: ic)
        let startHM = opening.start
        let endHM = opening.end

        if let ic {
            included = Self.initialBreakIncluded(initialChoice: ic, showsBreakControls: showsBreakControls)
            if let m = ic.otMultiplierOverride {
                otm = m
            }
        } else {
            // A new booking starts with the unpaid break on, as web (`breakRemoved` false); it only matters on a day whose
            // break is unpaid (`unpaidBreakAppliesOnDay`).
            included = Self.initialBreakIncluded(initialChoice: nil, showsBreakControls: showsBreakControls)
        }

        _startHour = State(initialValue: startHM.0)
        _startMinute = State(initialValue: startHM.1)
        _endHour = State(initialValue: endHM.0)
        _endMinute = State(initialValue: endHM.1)
        _lastValidStartHour = State(initialValue: startHM.0)
        _lastValidStartMinute = State(initialValue: startHM.1)
        _lastValidEndHour = State(initialValue: endHM.0)
        _lastValidEndMinute = State(initialValue: endHM.1)
        _breakIncluded = State(initialValue: included)
        _otRate = State(initialValue: otm)
        initialOtRate = otm
        openedTimes = (
            BookingHMTimePickerSupport.format(hour: startHM.0, minute: startHM.1),
            BookingHMTimePickerSupport.format(hour: endHM.0, minute: endHM.1)
        )
    }

    /// The start and finish the sheet opens on: the booking's own clock times exactly as stored (the wheels draw the
    /// nearest quarter hour, `onWheel`; RULEBOOK §37: a wheel nobody touched keeps the stored time), else the day's
    /// default (`customHoursPrefillForDays`, a set-window weekend day's window, the standard day). `policy` is the one in
    /// effect on `referenceDay`. 1.33.1: shared with `openingTimes`, so a caller can tell whether Save changed them.
    static func openingHoursAndMinutes(
        policy: OrgPayrollTimePolicy,
        referenceDay: Date,
        noteDays: [Date]?,
        initialChoice ic: OperativeDayBookingChoice?
    ) -> (start: (hour: Int, minute: Int), end: (hour: Int, minute: Int)) {
        let timeline = PayrollTimePolicyCatalog.timelinePolicy(for: referenceDay, policy: policy)
        // RULEBOOK 1.13.1 §4.3 `weekendCustomHoursDefault`: a set-window Saturday or Sunday opens on that day's window.
        let weekendPrefill = CanonicalBusinessEngine.weekendCustomHoursDefault(
            policy: policy,
            dayKey: CanonicalBusinessEngine.bookingDayKey(referenceDay)
        )
        // RULEBOOK 1.18.0 §4.3 `customHoursPrefillForDays`: one pair of times for every day this sheet books — the first
        // selected Saturday's window (Sunday's when Saturday is all hours at N×) for a weekend selection, the standard
        // day in effect on the first day for weekdays. A refused weekday + weekend mix keeps the day's own default.
        let selectionPrefill = CanonicalBusinessEngine.customHoursPrefill(
            on: (noteDays?.isEmpty == false ? noteDays : nil) ?? [referenceDay],
            fallbackPolicy: policy
        ).flatMap { $0.kind == .mixed ? nil : $0 }
        let defaultStart = selectionPrefill?.start ?? weekendPrefill?.start ?? timeline.standardWindowStart ?? policy.standardDayStart
        let defaultEnd = selectionPrefill?.end ?? weekendPrefill?.end ?? timeline.standardWindowEnd ?? policy.standardDayEnd

        if let ic {
            let s = ic.workStartTime?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let e = ic.workEndTime?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !s.isEmpty, !e.isEmpty {
                return BookingHMTimePickerSupport.clocks(start: s, end: e)
            }
        }
        return BookingHMTimePickerSupport.clocks(start: defaultStart, end: defaultEnd)
    }

    /// `openingHoursAndMinutes` as the "HH:mm" text Save hands back, for the policy the caller passes the sheet
    /// (resolved to the one in effect on `referenceDay`, as the sheet does).
    static func openingTimes(
        policy callerPolicy: OrgPayrollTimePolicy,
        referenceDay: Date,
        noteDays: [Date]? = nil,
        initialChoice: OperativeDayBookingChoice?
    ) -> (start: String, end: String) {
        let policy = CanonicalBusinessEngine.payrollPolicyInEffect(on: referenceDay, fallback: callerPolicy)
        let opening = openingHoursAndMinutes(policy: policy, referenceDay: referenceDay, noteDays: noteDays, initialChoice: initialChoice)
        return (
            BookingHMTimePickerSupport.format(hour: opening.start.0, minute: opening.start.1),
            BookingHMTimePickerSupport.format(hour: opening.end.0, minute: opening.end.1)
        )
    }

    /// `choice` for a stored AM or PM booking: it names its half, and one with no times of its own opens on that half of
    /// its day, as on the website (`editSlotOpenedTimes`), not on the whole day. Every other choice as it is.
    static func openedOnItsHalf(
        _ choice: OperativeDayBookingChoice, stored: TimeSlot, on day: Date, policy: OrgPayrollTimePolicy
    ) -> OperativeDayBookingChoice {
        let hasOwnTimes = [choice.workStartTime, choice.workEndTime].allSatisfy {
            !($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard stored == .morning || stored == .afternoon else { return choice }
        var opened = choice
        opened.timeSlot = stored
        guard !hasOwnTimes,
              let half = CanonicalBusinessEngine.editSlotOpenedTimes(
                  storedTimeSlot: stored.rawValue,
                  workStartTime: nil,
                  workEndTime: nil,
                  on: day,
                  fallbackPolicy: policy
              ) else { return opened }
        opened.workStartTime = half.start
        opened.workEndTime = half.end
        return opened
    }

    /// The stored AM or PM that a Save to the booking leaves as it is: the half `choice` names, while the times are the
    /// ones the sheet opened on (`timesheetReviewBookingEditWrites`: only other times make it custom hours, a changed
    /// break does not). Nil for everything else.
    static func untouchedHalf(
        of choice: OperativeDayBookingChoice?, openedTimes: (start: String, end: String), start: String, end: String
    ) -> TimeSlot? {
        guard let slot = choice?.timeSlot, slot == .morning || slot == .afternoon,
              openedTimes.start == start, openedTimes.end == end else { return nil }
        return slot
    }

    /// The slot the figures on screen are asked with, for the slot a Save leaves: an AM or PM is paid as its half,
    /// whatever its times or break. A Full day and Custom are asked as the times on screen.
    static func figuresSlot(saved: TimeSlot?) -> TimeSlot {
        guard let saved, saved == .morning || saved == .afternoon else { return .customHours }
        return saved
    }

    private var figuresSlot: TimeSlot {
        if onSaveNamedSlot != nil { return Self.figuresSlot(saved: currentSlot) }
        guard keepsUntouchedHalf else { return .customHours }
        return Self.figuresSlot(
            saved: Self.untouchedHalf(of: initialChoice, openedTimes: openedTimes, start: startText, end: endText)
        )
    }

    /// An older booking that runs past midnight (22:00–06:00) is saved as it is while its times stay the ones the sheet
    /// opened on (RULEBOOK 1.46.0 `revisedPayrollLineTimesError`: only blank or equal times are no times at all). A new
    /// overnight time is still refused.
    static func keepsStoredOvernight(
        start: String,
        end: String,
        policy: OrgPayrollTimePolicy,
        referenceDay: Date,
        noteDays: [Date]?,
        initialChoice: OperativeDayBookingChoice?
    ) -> Bool {
        guard let initialChoice,
              !(initialChoice.workStartTime ?? "").isEmpty, !(initialChoice.workEndTime ?? "").isEmpty else { return false }
        let opened = openingTimes(policy: policy, referenceDay: referenceDay, noteDays: noteDays, initialChoice: initialChoice)
        return opened.start == start && opened.end == end
            && CanonicalBusinessEngine.revisedPayrollLineTimesError(startTime: start, endTime: end) == nil
    }

    /// The Unpaid break state the sheet opens with: an existing booking's own stored state (`isBreakRemoved`), also when
    /// the sheet shows no break controls (a timesheet overtime line, whose Save keeps the stored break: the hours and
    /// the amount on screen are the ones saved), and on for a new booking (web `breakRemoved` false). Save writes
    /// `isBreakRemoved = !breakIncluded`, so a booking opened and saved unchanged keeps its stored break.
    static func initialBreakIncluded(initialChoice: OperativeDayBookingChoice?, showsBreakControls: Bool) -> Bool {
        guard let initialChoice else { return showsBreakControls }
        return !initialChoice.isBreakRemoved
    }

    private var startMinutes: Int {
        BookingHMTimePickerSupport.minutes(hour: startHour, minute: startMinute)
    }

    private var endMinutes: Int {
        BookingHMTimePickerSupport.minutes(hour: endHour, minute: endMinute)
    }

    private var startText: String {
        BookingHMTimePickerSupport.format(hour: startHour, minute: startMinute)
    }

    private var endText: String {
        BookingHMTimePickerSupport.format(hour: endHour, minute: endMinute)
    }

    private var resolvedOtMultiplierOverride: Double? {
        guard allowsOtMultiplierOverride else { return nil }
        return otRate
    }

    /// `overtimeRateControl` for the times on screen (the booking's day, `figuresSlot`).
    private var overtimeRateControl: OvertimeRateControl? {
        CanonicalBusinessEngine.overtimeRateControl(
            OvertimeBookingInput(
                id: "edit",
                collection: "bookings",
                personId: "",
                dayKey: CanonicalBusinessEngine.bookingDayKey(rulebookDay),
                timeSlot: figuresSlot.rawValue,
                workStartTime: startText,
                workEndTime: endText,
                isBreakRemoved: !breakIncluded,
                otMultiplierOverride: otRate
            ),
            organization: OrganizationRulebookContext.payrollPolicyDocument ?? [:]
        )
    }

    /// RULEBOOK 1.32.0 §25 `overtimeRateCreateControl` for the booking's day, on a create sheet only (nil otherwise):
    /// the rate is shown pre-filled with the organisation's (`otRate` nil) even before the times reach overtime.
    private var createRateControl: OvertimeRateCreateControl? {
        guard createsBooking else { return nil }
        return CanonicalBusinessEngine.overtimeRateCreateControl(on: rulebookDay)
    }

    /// The rate a pick leaves on screen. On a create sheet `overtimeMultiplierCreateFields` decides: a pick equal to
    /// the organisation's rate for the day is the organisation's (nil), so nothing is stored for it (decision A).
    private func pickedRate(_ value: Double?) -> Double? {
        guard let value, let control = createRateControl else { return value }
        return CanonicalBusinessEngine.overtimeMultiplierCreateFields(
            chosen: value,
            organizationMultiplier: control.organizationMultiplier
        )
    }

    /// The control's steps, plus an older stored rate outside them so it is shown as it is.
    private func overtimeRateChoices(_ control: OvertimeRateControl) -> [Double] {
        var steps = control.steps
        if let initialOtRate, !steps.contains(where: { abs($0 - initialOtRate) < 0.0001 }) { steps.append(initialOtRate) }
        return steps
    }

    private var probeBooking: Booking {
        OperativeDayBookingChoice(
            timeSlot: figuresSlot,
            workStartTime: startText,
            workEndTime: endText,
            isBreakRemoved: !breakIncluded,
            otMultiplierOverride: resolvedOtMultiplierOverride
        ).bookingProbe(operativeId: UUID(), projectId: UUID(), date: referenceDay, bookedBy: "")
    }

    private var breakdown: BookingEditHoursBreakdown {
        BookingEditHoursBreakdown.compute(
            booking: probeBooking,
            policy: policy,
            day: referenceDay,
            breakIncluded: breakIncluded
        )
    }

    private func formatHours(_ h: Double) -> String {
        ScheduleCoverageFormat.hours(h)
    }

    var body: some View {
        Group {
            if embedsNavigation {
                NavigationStack { customHoursForm }
            } else {
                customHoursForm
            }
        }
    }

    // MARK: Layout (docs/design/booking-ui 3.5 Edit booking; the Hours sheet is the same layout without a person row)

    /// The breakdown figures move into the navy header ("AT A GLANCE" + stat row) when there is one breakdown for the
    /// day on screen. A weekend selection keeps its per-day rows (`weekendBookingBreakdown`) in the sheet instead.
    private var showsGlance: Bool {
        showsBreakdown && !selectionHasWeekend && endMinutes > startMinutes
    }

    /// "· break included" in THE DAY card: the old footer "The break is included within this booking." (same condition).
    private var showsBreakIncludedNote: Bool {
        showsFooterNote && breakApplies && breakIncluded
    }

    /// On site = finish − start, clock time (owner decision 2). Display arithmetic on the times on screen.
    private var onSiteHours: Double {
        // RULEBOOK 1.46.0 (timesheet Edit hours only): a finish before the start runs past midnight.
        let span = endMinutes - startMinutes
        if allowsOvernight && span < 0 { return Double(span + 24 * 60) / 60.0 }
        return Double(max(0, span)) / 60.0
    }

    /// RULEBOOK 1.39.0 `bookingBreakText`: the booking day's own lunch break, from the working hours in effect on it.
    private var dayBreakText: RulebookBookingBreakText? {
        CanonicalBusinessEngine.bookingBreakText(on: rulebookDay, fallbackPolicy: policy)
    }

    /// RULEBOOK 1.39.0 `bookingBreakDeductionText` for the times on screen (`payrollHoursResult.unpaidBreakHours`).
    private var bookingBreakDeduction: String? {
        CanonicalBusinessEngine.bookingBreakDeductionText(
            on: rulebookDay, timeSlot: figuresSlot.rawValue, start: startText, end: endText,
            isBreakRemoved: !breakIncluded, fallbackPolicy: policy
        )
    }

    private var paidPerDaySuffix: String {
        noteDays.count > 1 ? " per day" : ""
    }

    private var saveButtonTitle: String {
        if let saveTitleOverride { return saveTitleOverride }
        // RULEBOOK 1.39.0 `saveHoursLabel`: "Save · 17.5 hours" (never "paid").
        return showsGlance ? (CanonicalBusinessEngine.saveHoursLabel(breakdown.totalHours) ?? "Save · \(formatHours(breakdown.totalHours)) hours") : "Save"
    }

    private var customHoursForm: some View {
        let bd = breakdown
        return ZStack(alignment: .top) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    navyHeader(bd)
                    sheetContent(bd)
                        .padding(.bottom, 24)
                        .ppContentSheet()
                }
            }
            .background(PPColor.page.ignoresSafeArea())

            if let timeValidationBanner {
                timeValidationBannerView(timeValidationBanner)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                // RULEBOOK 1.72.0 §8: a timesheet reviewer's ⚙ says the save changes the booking itself.
                if let saveNote {
                    Text(saveNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(PPColor.page)
                        .accessibilityIdentifier("operativeCustomHours.saveNote")
                }
                PPBottomActionBar(
                    title: saveButtonTitle,
                    isEnabled: !isSaving,
                    isBusy: isSaving,
                    accessibilityIdentifier: "operativeCustomHours.save",
                    action: { validateAndSave() }
                )
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.82), value: timeValidationBanner)
        .onChange(of: weekendBreakdownInput, initial: true) { _, _ in
            refreshWeekendBreakdown()
        }
        .onChange(of: rateFiguresInput, initial: true) { _, _ in
            refreshRateFigures()
        }
        .onChange(of: "\(startText)|\(endText)") { _, _ in
            syncSlotWithTimes()
        }
        .onAppear {
            // A stored Full day / AM / PM opens on its own window (display only; Save unchanged keeps it as stored).
            if pickedSlot == nil, onSaveNamedSlot != nil, let stored = storedNamedSlot {
                selectSlot(stored)
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: onCancel)
                    .buttonStyle(PPOnNavyPillButtonStyle())
                    .accessibilityIdentifier("operativeCustomHours.cancel")
            }
            if onDelete != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        confirmDelete = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(PPOnNavyPillButtonStyle(tint: Color(ppHex: 0xFF6B70)))
                    .disabled(deleteDisabledReason != nil)
                    .opacity(deleteDisabledReason != nil ? 0.5 : 1)
                    .accessibilityIdentifier("operativeCustomHours.deleteBooking")
                    .accessibilityLabel("Delete booking")
                }
            } else {
                // Hours sheet and other create / no-delete callers (3.5 "Hours sheet"): Cancel and Save in the header,
                // no delete. Same validateAndSave as the bottom bar.
                ToolbarItem(placement: .confirmationAction) {
                    Button(saveTitleOverride ?? "Save") { validateAndSave() }
                        .buttonStyle(PPOnNavyPillButtonStyle())
                        .disabled(isSaving)
                        .opacity(isSaving ? 0.5 : 1)
                        .accessibilityIdentifier("operativeCustomHours.saveTop")
                }
            }
        }
        .confirmationDialog(
            "Delete this booking?",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("Delete booking", role: .destructive) {
                onDelete?()
            }
                .accessibilityIdentifier("operativeCustomHours.deleteBooking2")
            Button("Keep booking", role: .cancel) {}
                .accessibilityIdentifier("operativeCustomHours.keepBooking")
        } message: {
            Text("This removes it from the schedule, daily overview, warnings, weekly report, timesheets, and My Schedule.")
        }
        .sheet(isPresented: $showingRateSheet) {
            overtimeRateSheet(bd)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(
            isPresented: Binding(
                get: { breakWarningMessage != nil },
                set: { if !$0 { breakWarningMessage = nil } }
            ),
            onDismiss: { runBreakWarningChoice() }
        ) {
            breakWarningSheet(bd)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }

    // MARK: Navy header

    private func navyHeader(_ bd: BookingEditHoursBreakdown) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            if timeValidationBanner != nil {
                Color.clear.frame(height: 36)
            }
            headerSection
            if showsGlance {
                PPGlanceHeadline(
                    eyebrow: onDelete != nil || headerName != nil ? "This booking at a glance" : "At a glance",
                    // RULEBOOK 1.39.0 `bookingHoursCountText`: "17.5 hours" (never "17.5h paid").
                    primary: "\(CanonicalBusinessEngine.bookingHoursCountText(bd.totalHours) ?? "\(formatHours(bd.totalHours)) hours")\(paidPerDaySuffix)",
                    secondary: "\(formatHours(onSiteHours))h on site"
                )
                PPStatRow(items: glanceStats(bd))
            }
            theDayCard
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 12)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    /// RULEBOOK 1.39.0 `bookingHoursTiles` (owner option A, 11 Nov): the standard hours with the unpaid break on the
    /// same tile ("9" "Standard (−0.5 break)") and the hours at the multiplier ("6" "OT", with its "× rate = paid"
    /// text from `payrollMultipliedHours`); no separate break tile. Bound, never recalculated here.
    private func glanceStats(_ bd: BookingEditHoursBreakdown) -> [PPStatItem] {
        let tiles = CanonicalBusinessEngine.bookingHoursTiles(
            on: rulebookDay,
            timeSlot: figuresSlot.rawValue,
            start: startText,
            end: endText,
            isBreakRemoved: !breakIncluded,
            otMultiplierOverride: resolvedOtMultiplierOverride,
            fallbackPolicy: policy
        )
        let multiplied = bd.result.multipliedHours
        return tiles.map { tile in
            tile.kind == "overtime"
                ? PPStatItem(id: "overtime", value: tile.value, label: tile.label, detail: multiplied?.text, tint: PPColor.warningAmber)
                : PPStatItem(id: "standard", value: tile.value, label: tile.label)
        }
    }

    @ViewBuilder
    private var headerSection: some View {
        if let headerName, !headerName.isEmpty {
            HStack(spacing: 12) {
                PPInitialsAvatar(
                    initials: headerInitials ?? PlannerUIInitials.from(headerName),
                    family: .plan,
                    size: 44
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(headerName)
                        .font(.system(.title3, design: .rounded))
                        .fontWeight(.bold)
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(PPColor.onNavySecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .accessibilityElement(children: .combine)
        } else if let subtitle, !subtitle.isEmpty {
            Text(subtitle)
                .font(.subheadline)
                .foregroundStyle(PPColor.onNavySecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// THE DAY: the times, "· break included", and the existing 24h timeline with its legend.
    private var theDayCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            PPOnNavyEyebrow(text: "The day")
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("\(startText) – \(endText)")
                    .font(.headline)
                    .monospacedDigit()
                    .foregroundStyle(.white)
                if showsBreakIncludedNote, let breakText = dayBreakText {
                    // RULEBOOK 1.39.0 `bookingBreakText`: "· 30 min unpaid break 11:30–12:00" (was "· break included").
                    Text("· \(breakText.label)")
                        .font(.subheadline)
                        .foregroundStyle(PPColor.onNavySecondary)
                }
            }
            if endMinutes > startMinutes {
                BookingHoursTimelineBar(
                    policy: policy,
                    referenceDay: referenceDay,
                    startMinutes: startMinutes,
                    endMinutes: endMinutes,
                    breakIncluded: breakIncluded,
                    forceSolidBlue: forceSolidBlueTimeline
                )
                if !forceSolidBlueTimeline {
                    PPTimelineLegend(
                        showsBreak: showsBreakControls && breakApplies && breakIncluded,
                        textColor: PPColor.onNavySecondary
                    )
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(PPColor.onNavyStroke, lineWidth: 0.5)
        )
    }

    private func timeValidationBannerView(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.body)
                .foregroundStyle(ProjectWorksRevampColors.upcomingAmber)
            Text(text)
                .font(.footnote.weight(.medium))
                .foregroundStyle(ProjectWorksRevampColors.ink)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(ProjectWorksRevampColors.surface)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .shadow(color: Color.black.opacity(0.12), radius: 8, y: 2)
    }

    // MARK: Sheet

    private func sheetContent(_ bd: BookingEditHoursBreakdown) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            WeekendBookingNoteView(days: noteDays, policy: policy)
                .padding(.top, 14)
            if onDelete != nil, let deleteDisabledReason {
                Label(deleteDisabledReason, systemImage: "wifi.slash")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("offlinePolicy.onlineOnlyMessage")
            }
            if showsPayeNote {
                Label("This user is PAYE and is not paid hourly.", systemImage: "info.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let jobMove {
                PPSheetSectionTitle("Job")
                jobMove
            }
            PPSheetSectionTitle("Hours")
            slotChoiceCard
            hoursCard
            if showsBreakControls && breakApplies {
                breakToggleCard
                if showsFooterNote && !breakIncluded {
                    breakRemovedNote
                }
            }
            if showsBreakControls, allowsOtMultiplierOverride, let control = overtimeRateControl,
               control.show || otRate != nil || createRateControl != nil {
                overtimeRateCard(control)
            }
            if showsBreakdown, let hoursBreakdown {
                // RULEBOOK 1.62.0: Normal hours / Overtime / Total paid hours, the same text as web.
                HoursBreakdownCardView(breakdown: hoursBreakdown)
            }
            if let amountPreview {
                HStack {
                    Text("Revised amount (this booking)")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(amountPreview(startText, endText, !breakIncluded, otRate) ?? "—")
                        .font(.subheadline.weight(.bold))
                }
                .accessibilityIdentifier("timesheets.editHours.revisedAmount")
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(PPColor.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// This sheet with the timesheet Edit hours revised-amount row (`amountPreview`).
    /// RULEBOOK 1.72.0 §8: a timesheet reviewer's ⚙ saves to the booking.
    func withSaveToBooking(title: String, note: String) -> Self {
        var copy = self
        copy.saveTitleOverride = title
        copy.saveNote = note
        copy.keepsUntouchedHalf = true
        return copy
    }

    func withAmountPreview(
        allowsOvernight: Bool = false,
        _ preview: @escaping (_ start: String, _ end: String, _ breakRemoved: Bool, _ otMultiplier: Double?) -> String?
    ) -> Self {
        var copy = self
        copy.amountPreview = preview
        copy.allowsOvernight = allowsOvernight
        return copy
    }

    /// Edit booking: offer the booking's slot choices (owner 23 Nov). `stored` is the booking's own slot; a named slot
    /// saved through `onSaveNamedSlot`, custom hours through the usual `onSave`.
    func withSlotChoice(
        stored: TimeSlot,
        onSaveNamedSlot: @escaping (_ slot: TimeSlot, _ isBreakRemoved: Bool, _ otMultiplier: Double?) -> Void
    ) -> Self {
        var copy = self
        copy.editingStoredSlot = stored
        copy.onSaveNamedSlot = onSaveNamedSlot
        return copy
    }

    func withJobMove(_ card: BookingJobMoveCard) -> Self {
        var copy = self
        copy.jobMove = card
        return copy
    }

    /// A page that stays open under this sheet's Save until the answer is there (Book labour).
    func withSaving(_ saving: Bool) -> Self {
        var copy = self
        copy.isSaving = saving
        return copy
    }

    /// The stored slot when it is a named slot (Full day, AM, PM); nil for custom hours.
    private var storedNamedSlot: TimeSlot? {
        guard let stored = editingStoredSlot else { return nil }
        switch CanonicalBusinessEngine.rulebookSlot(stored.rawValue) {
        case .fullDay: return .fullDay
        case .am: return .morning
        case .pm: return .afternoon
        default: return nil
        }
    }

    /// The slot on screen: the chip picked, else the stored named slot, else custom hours.
    private var currentSlot: TimeSlot {
        pickedSlot ?? storedNamedSlot ?? .customHours
    }

    /// AM | PM | Full day | Custom, as the scheduling wizard: `slotOffered` on the booking day (a stored slot always
    /// shows). Empty when the sheet offers no slot choice, or only Custom would show.
    private var slotChoiceItems: [PPSegmentItem<TimeSlot>] {
        guard onSaveNamedSlot != nil, let stored = editingStoredSlot else { return [] }
        let offered = RulebookBookingSlot.allCases.filter {
            CanonicalBusinessEngine.slotOffered($0, on: rulebookDay, storedTimeSlot: stored.rawValue)
        }
        var items: [PPSegmentItem<TimeSlot>] = []
        if offered.contains(.am) {
            items.append(PPSegmentItem(id: .morning, title: "AM", accessibilityIdentifier: "operativeCustomHours.slot.am"))
        }
        if offered.contains(.pm) {
            items.append(PPSegmentItem(id: .afternoon, title: "PM", accessibilityIdentifier: "operativeCustomHours.slot.pm"))
        }
        if offered.contains(.fullDay) {
            items.append(PPSegmentItem(id: .fullDay, title: "Full day", accessibilityIdentifier: "operativeCustomHours.slot.fullDay"))
        }
        guard !items.isEmpty else { return [] }
        items.append(PPSegmentItem(id: .customHours, title: "Custom", accessibilityIdentifier: "operativeCustomHours.slot.custom"))
        return items
    }

    /// The wheel times a named slot shows (display only): the booking's own stored clock times when it is the stored
    /// slot and has them; else the slot's window from the rulebook (`halfDayWindows`: the AM / PM half, the standard
    /// day for Full day); else the day's default opening times.
    private func namedSlotTimes(_ slot: TimeSlot) -> (start: String, end: String) {
        if slot == storedNamedSlot, let ic = initialChoice,
           let s = ic.workStartTime?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty,
           let e = ic.workEndTime?.trimmingCharacters(in: .whitespacesAndNewlines), !e.isEmpty,
           ic.timeSlot == slot {
            return Self.openingTimes(policy: policy, referenceDay: rulebookDay, initialChoice: ic)
        }
        if let windows = CanonicalBusinessEngine.halfDayWindows(CanonicalStandardDayInput(policy: policy)) {
            let window: CanonicalMinuteInterval
            switch slot {
            case .morning: window = windows.am
            case .afternoon: window = windows.pm
            default: window = windows.day
            }
            return (ManagerScheduleInterval.formatMinutes(window.start), ManagerScheduleInterval.formatMinutes(window.end))
        }
        return Self.openingTimes(policy: policy, referenceDay: rulebookDay, initialChoice: .legacy(slot))
    }

    private func selectSlot(_ slot: TimeSlot) {
        let onScreen = BookingWheelTimesOnScreen(
            startHour: startHour, startMinute: startMinute, endHour: endHour, endMinute: endMinute
        )
        var named = onScreen
        if slot != .customHours {
            let times = namedSlotTimes(slot)
            let (start, end) = BookingHMTimePickerSupport.clocks(start: times.start, end: times.end)
            named = BookingWheelTimesOnScreen(
                startHour: start.hour, startMinute: start.minute, endHour: end.hour, endMinute: end.minute
            )
        }
        let picked = BookingWheelTimesOnScreen.afterPicking(
            slot, from: currentSlot, onScreen: onScreen, kept: keptCustomTimes, named: named
        )
        keptCustomTimes = picked.kept
        pickedSlot = slot
        guard let shown = picked.shown else { return }
        startHour = shown.startHour
        startMinute = shown.startMinute
        endHour = shown.endHour
        endMinute = shown.endMinute
        lastValidStartHour = shown.startHour
        lastValidStartMinute = shown.startMinute
        lastValidEndHour = shown.endHour
        lastValidEndMinute = shown.endMinute
    }

    /// Changing the times on the wheels away from a named slot's times makes the booking custom hours.
    private func syncSlotWithTimes() {
        guard onSaveNamedSlot != nil, currentSlot != .customHours else { return }
        let times = namedSlotTimes(currentSlot)
        if times.start != startText || times.end != endText {
            pickedSlot = .customHours
        }
    }

    @ViewBuilder
    private var slotChoiceCard: some View {
        let items = slotChoiceItems
        if !items.isEmpty {
            PPSegmentedPills(
                items: items,
                isSelected: { $0 == currentSlot },
                onSelect: { selectSlot($0) }
            )
        }
    }

    /// The rulebook's refusal for these times when the sheet allows overnight (`revisedPayrollLineTimesError`), else nil.
    private func overnightTimesError(start: String, end: String) -> String? {
        CanonicalBusinessEngine.revisedPayrollLineTimesError(startTime: start, endTime: end)
    }

    private enum TimeField: Hashable {
        case start, end
    }

    private func toggleTimeField(_ field: TimeField) {
        withAnimation(.easeInOut(duration: 0.2)) {
            expandedTimeField = expandedTimeField == field ? nil : field
        }
    }

    /// Start / End tiles open the existing quarter-hour wheel (same bindings, same start-before-end guard). With
    /// `showsInlineWheels` both wheels are open side by side instead (the same bindings and guard).
    @ViewBuilder
    private var hoursCard: some View {
        if showsInlineWheels {
            inlineWheelsCard
        } else {
            tileHoursCard
        }
    }

    private var inlineWheelsCard: some View {
        HStack(alignment: .top, spacing: 8) {
            BookingHMTimePickerColumn(title: "START", hour: startHourBinding, minute: startMinuteBinding)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("operativeCustomHours.inlineStart")
            BookingHMTimePickerColumn(title: "FINISH", hour: endHourBinding, minute: endMinuteBinding)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("operativeCustomHours.inlineEnd")
        }
        .ppBookingCard(padding: 12)
    }

    private var tileHoursCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Button { toggleTimeField(.start) } label: {
                    PPTimeTileLabel(title: "Start", value: startText, isActive: expandedTimeField == .start)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("operativeCustomHours.startTile")
                .accessibilityHint("Opens the start time picker")
                Button { toggleTimeField(.end) } label: {
                    PPTimeTileLabel(title: "End", value: endText, isActive: expandedTimeField == .end)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("operativeCustomHours.endTile")
                .accessibilityHint("Opens the end time picker")
            }
            if let field = expandedTimeField {
                BookingHMTimePickerColumn(
                    title: field == .start ? "START" : "END",
                    hour: field == .start ? startHourBinding : endHourBinding,
                    minute: field == .start ? startMinuteBinding : endMinuteBinding
                )
                .id(field)
                .transition(.opacity)
            }
        }
        .ppBookingCard(padding: 12)
    }

    private var startOnWheel: (hour: Int, minute: Int) { BookingHMTimePickerSupport.onWheel(hour: startHour, minute: startMinute) }
    private var endOnWheel: (hour: Int, minute: Int) { BookingHMTimePickerSupport.onWheel(hour: endHour, minute: endMinute) }

    // A wheel that reports the row it already shows was not touched: a stored 07:40 stays 07:40.
    private var startHourBinding: Binding<Int> {
        Binding(
            get: { startOnWheel.hour },
            set: { if $0 != startOnWheel.hour { applyStartChange(hour: $0, minute: startOnWheel.minute) } }
        )
    }

    private var startMinuteBinding: Binding<Int> {
        Binding(
            get: { startOnWheel.minute },
            set: { if $0 != startOnWheel.minute { applyStartChange(hour: startOnWheel.hour, minute: $0) } }
        )
    }

    private var endHourBinding: Binding<Int> {
        Binding(
            get: { endOnWheel.hour },
            set: { if $0 != endOnWheel.hour { applyEndChange(hour: $0, minute: endOnWheel.minute) } }
        )
    }

    private var endMinuteBinding: Binding<Int> {
        Binding(
            get: { endOnWheel.minute },
            set: { if $0 != endOnWheel.minute { applyEndChange(hour: endOnWheel.hour, minute: $0) } }
        )
    }

    private func applyStartChange(hour: Int, minute: Int) {
        let candidate = BookingHMTimePickerSupport.minutes(hour: hour, minute: minute)
        if allowsOvernight {
            if let message = overnightTimesError(start: BookingHMTimePickerSupport.format(hour: hour, minute: minute), end: endText) {
                revertStartToLastValid()
                showTimeBanner(message)
                return
            }
        } else if candidate >= endMinutes {
            revertStartToLastValid()
            showTimeBanner("The start time cannot be later than the end time.")
            return
        }
        startHour = hour
        startMinute = minute
        lastValidStartHour = hour
        lastValidStartMinute = minute
    }

    private func applyEndChange(hour: Int, minute: Int) {
        let candidate = BookingHMTimePickerSupport.minutes(hour: hour, minute: minute)
        if allowsOvernight {
            if let message = overnightTimesError(start: startText, end: BookingHMTimePickerSupport.format(hour: hour, minute: minute)) {
                revertEndToLastValid()
                showTimeBanner(message)
                return
            }
        } else if candidate <= startMinutes {
            revertEndToLastValid()
            showTimeBanner("The end time cannot be earlier than the start time.")
            return
        }
        endHour = hour
        endMinute = minute
        lastValidEndHour = hour
        lastValidEndMinute = minute
    }

    private func revertStartToLastValid() {
        startHour = lastValidStartHour
        startMinute = lastValidStartMinute
    }

    private func revertEndToLastValid() {
        endHour = lastValidEndHour
        endMinute = lastValidEndMinute
    }

    private func showTimeBanner(_ message: String) {
        timeValidationBanner = message
        bannerDismissTask?.cancel()
        bannerDismissTask = Task {
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            await MainActor.run {
                if timeValidationBanner == message {
                    timeValidationBanner = nil
                }
            }
        }
    }

    private var breakToggleCard: some View {
        HStack(spacing: 12) {
            PPIconTile(symbol: "cup.and.saucer.fill", family: breakIncluded ? .trade : .system, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text("Unpaid break")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(
                    breakIncluded
                        // RULEBOOK 1.39.0 (review) `bookingBreakDeductionText`: what the break takes off THIS booking —
                        // "30 mins deducted 11:30–12:00" or "15 mins deducted (11:30–11:45 covered)"; when nothing comes
                        // off, the day's break as it is set (`bookingBreakText.label`), never a deduction.
                        ? (bookingBreakDeduction ?? dayBreakText?.label ?? "No unpaid break taken off")
                        : "Removed · full hours in total"
                )
                .font(.footnote)
                .foregroundStyle(breakIncluded ? Color.secondary : PPChipTone.amber.ink)
            }
            Spacer(minLength: 8)
            Toggle("Unpaid break", isOn: $breakIncluded)
                .accessibilityIdentifier("operativeCustomHours.toggle")
                .labelsHidden()
        }
        .ppBookingCard(padding: 12)
    }

    /// The old footer's amber note when the unpaid break is removed (same condition, same text).
    private var breakRemovedNote: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(PPBookingColor.overtimeDeep)
            Text("Operative will be paid for the full elapsed hours. This time will be included within the weekly report and invoicing.")
                .font(.footnote.weight(.medium))
                .foregroundStyle(PPChipTone.amber.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PPChipTone.amber.background, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: Overtime rate (RULEBOOK 1.29.0 §25 `overtimeRateControl`)

    /// One rate the booking can take: nil = the organisation's (follows a later Org settings change), else a custom
    /// value. The figures come from re-running the existing probe at that rate (`refreshRateFigures`).
    private func rateOption(_ value: Double?, control: OvertimeRateControl) -> OvertimeRateOption {
        OvertimeRateOption(
            value: value,
            title: "×\(ScheduleCoverageFormat.hours(value ?? control.organizationMultiplier))",
            figure: rateFigures[value]
        )
    }

    /// ×1, Org, ×2, ×3 (owner decision 5), plus the booking's own rate when it is none of those.
    private func quickRateOptions(_ control: OvertimeRateControl) -> [OvertimeRateOption] {
        let choices = overtimeRateChoices(control)
        func offered(_ v: Double) -> Bool { choices.contains { abs($0 - v) < 0.0001 } }
        var out: [OvertimeRateOption] = []
        if offered(1) { out.append(rateOption(1, control: control)) }
        out.append(rateOption(nil, control: control))
        if offered(2) { out.append(rateOption(2, control: control)) }
        if offered(3) { out.append(rateOption(3, control: control)) }
        if let current = otRate, !out.contains(where: { $0.matches(current) }) {
            out.append(rateOption(current, control: control))
        }
        return out
    }

    private func overtimeRateCard(_ control: OvertimeRateControl) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Overtime rate")
                    .font(.headline)
                Spacer(minLength: 8)
                Button("More rates") { showingRateSheet = true }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(PPColor.brand)
                    .accessibilityIdentifier("operativeCustomHours.overtimeRate")
                    .accessibilityHint("Shows every overtime rate for this booking")
            }
            HStack(spacing: 8) {
                ForEach(quickRateOptions(control)) { option in
                    rateChip(option, isSelected: option.isSelected(otRate))
                }
            }
            Text("Only prices this booking's overtime. Signed timesheets keep their figures.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .ppBookingCard(padding: 12)
    }

    private func rateChip(_ option: OvertimeRateOption, isSelected: Bool) -> some View {
        let caption = rateChipCaption(option)
        return Button {
            otRate = pickedRate(option.value)
        } label: {
            VStack(spacing: 2) {
                Text(option.title)
                    .font(.subheadline.weight(.bold))
                    .monospacedDigit()
                Text(caption)
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .opacity(0.85)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundStyle(isSelected ? Color.white : Color.primary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(
                isSelected ? PPBookingColor.selected : PPBookingColor.field,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("operativeCustomHours.overtimeRate.\(option.id)")
        .accessibilityLabel(option.value == nil ? "Organisation rate \(option.title)" : "Rate \(option.title)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    /// The chip's second line: the paid overtime hours at that rate ("6h"), "Org · 6h" on the organisation chip.
    private func rateChipCaption(_ option: OvertimeRateOption) -> String {
        var paid: String? = nil
        if let figure = option.figure, let multiplied = figure.multiplied {
            paid = "\(formatHours(multiplied.paidHours))h"
        }
        if option.value == nil {
            if let paid { return "Org · \(paid)" }
            return "Org default"
        }
        return paid ?? "–"
    }

    /// What the per-rate figures depend on; they are re-run only when it changes (memoised, never per redraw).
    private var rateFiguresInput: String {
        "\(figuresSlot.rawValue)|\(startText)|\(endText)|\(breakIncluded)|\(allowsOtMultiplierOverride)"
    }

    /// Re-runs the existing probe (`OperativeDayBookingChoice.bookingProbe` → `PayrollHoursEngine.compute`, the
    /// rulebook's `payrollHoursResult`) once per offered rate. Nothing is multiplied in the view.
    private func refreshRateFigures() {
        guard allowsOtMultiplierOverride, endMinutes > startMinutes, let control = overtimeRateControl else {
            rateFigures = [:]
            return
        }
        var rates: [Double?] = [nil]
        rates.append(contentsOf: overtimeRateChoices(control).map { Optional($0) })
        var out: [Double?: OvertimeRateFigure] = [:]
        for rate in rates {
            let probe = OperativeDayBookingChoice(
                timeSlot: figuresSlot,
                workStartTime: startText,
                workEndTime: endText,
                isBreakRemoved: !breakIncluded,
                otMultiplierOverride: rate
            ).bookingProbe(operativeId: UUID(), projectId: UUID(), date: referenceDay, bookedBy: "")
            let result = PayrollHoursEngine.compute(booking: probe, day: referenceDay, policy: policy)
            out[rate] = OvertimeRateFigure(
                multiplied: result.multipliedHours,
                totalPaidHours: probe.paidBookedHours(policy: policy)
            )
        }
        rateFigures = out
    }

    /// "This booking has 4h of overtime (16:00 – 20:00)", from the result's multiplied segments.
    private func overtimeSummary(_ bd: BookingEditHoursBreakdown) -> String {
        guard let multiplied = bd.result.multipliedHours, multiplied.clockHours > 0.005 else {
            return "This booking has no overtime at these times."
        }
        let spans = bd.result.segments
            .filter { $0.kind != .standardWindow }
            .compactMap { segment -> String? in
                guard let s = segment.clockStart, let e = segment.clockEnd else { return nil }
                return "\(s) – \(e)"
            }
            .joined(separator: ", ")
        let base = "This booking has \(formatHours(multiplied.clockHours))h of overtime"
        return spans.isEmpty ? base : "\(base) (\(spans))"
    }

    @ViewBuilder
    private func overtimeRateSheet(_ bd: BookingEditHoursBreakdown) -> some View {
        if let control = overtimeRateControl {
            OvertimeRateSheet(
                organization: rateOption(nil, control: control),
                organizationLabel: control.organizationLabel,
                customOptions: overtimeRateChoices(control).map { rateOption($0, control: control) },
                overtimeSummary: overtimeSummary(bd),
                initial: otRate,
                onUse: { picked in
                    otRate = pickedRate(picked)
                    showingRateSheet = false
                },
                onClose: { showingRateSheet = false }
            )
        } else {
            Text("Overtime rates are not available for this booking.")
                .padding()
        }
    }

    // MARK: Unpaid break warning (3.7; RULEBOOK 1.13.0 §8 `customHoursBreakWarning`)

    private typealias BreakWarningChoice = UnpaidBreakWarningChoice

    private func breakWarningSheet(_ bd: BookingEditHoursBreakdown) -> some View {
        // "Pay the full day": the same probe with the unpaid break off (`BookingEditHoursBreakdown.compute`).
        let fullDay = BookingEditHoursBreakdown.compute(
            booking: probeBooking,
            policy: policy,
            day: referenceDay,
            breakIncluded: false
        )
        let range = ScheduleHoursTimelineSupport.breakRange(
            policy: policy,
            day: referenceDay,
            workStart: startMinutes,
            workEnd: endMinutes,
            breakIncluded: true
        )
        let deductedMinutes = Int((bd.result.unpaidBreakHours * 60).rounded())
        return UnpaidBreakWarningSheet(
            message: breakWarningMessage ?? "",
            startText: startText,
            endText: endText,
            workStart: startMinutes,
            workEnd: endMinutes,
            breakStart: range?.0,
            breakEnd: range?.1,
            breakMinutes: deductedMinutes > 0 ? deductedMinutes : dayBreakMinutes,
            payFullDayHours: fullDay.totalHours,
            keepBreakHours: bd.totalHours,
            onPayFullDay: {
                breakWarningChoice = .payFullDay
                breakWarningMessage = nil
            },
            onKeepBreak: {
                breakWarningChoice = .keepBreak
                breakWarningMessage = nil
            },
            onGoBack: {
                breakWarningChoice = nil
                breakWarningMessage = nil
            }
        )
    }

    /// Runs after the warning has gone, as the old alert's buttons did. "Keep the break" is the old "Save anyway";
    /// "Pay the full day" is the Unpaid break toggle switched off and then that same save (both view state only).
    private func runBreakWarningChoice() {
        guard let choice = breakWarningChoice else { return }
        breakWarningChoice = nil
        // "Keep the break" leaves the Unpaid break exactly as it is (a stored choice is never flipped, guardrail 7).
        breakIncluded = choice.breakIncluded(after: breakIncluded)
        validateAndSave(breakWarningConfirmed: true)
    }

    /// What the weekend rows depend on; they are recomputed only when it changes.
    private var weekendBreakdownInput: String {
        "\(figuresSlot.rawValue)|\(startText)|\(endText)|\(breakIncluded)|\(otRate.map { String($0) } ?? "org")"
    }

    /// RULEBOOK 1.62.0 §4.3 `bookingHoursBreakdownDays`: "How the hours add up" for every booked day (not when the times
    /// are not a valid same-day window). RULEBOOK 1.43.0 §25: priced at the booking's own overtime rate on screen
    /// (`resolvedOtMultiplierOverride`; nil = the organisation's), so the card is what the booking is paid.
    private func refreshWeekendBreakdown() {
        selectionHasWeekend = noteDays.contains { CanonicalBusinessEngine.isWeekendDayKey(CanonicalBusinessEngine.bookingDayKey($0)) }
        guard endMinutes > startMinutes else {
            hoursBreakdown = nil
            return
        }
        hoursBreakdown = CanonicalBusinessEngine.hoursBreakdown(
            on: noteDays,
            timeSlot: figuresSlot.rawValue,
            start: startText,
            end: endText,
            isBreakRemoved: !breakIncluded,
            fallbackPolicy: policy,
            otMultiplierOverride: resolvedOtMultiplierOverride
        )
    }

    private func validateAndSave(breakWarningConfirmed: Bool = false) {
        errorMessage = nil
        // Owner 23 Nov: a named slot (Full day, or the stored AM / PM) saves as that slot — never as custom hours, and
        // without the custom-hours break warning (a named slot is paid by its slot).
        if let onSaveNamedSlot, currentSlot != .customHours {
            guard let otOut = validatedOtMultiplier() else { return }
            // RULEBOOK §4.3: a named AM / PM never takes the unpaid break, so a newly chosen AM / PM writes false; a
            // FULL DAY keeps the sheet's own break setting. The stored slot saved again keeps its stored value when
            // the sheet shows no break controls, so an unchanged save writes nothing for the field.
            let storedBreakRemoved = initialChoice?.isBreakRemoved ?? false
            let breakRemoved: Bool
            switch currentSlot {
            case .fullDay:
                breakRemoved = showsBreakControls ? !breakIncluded : storedBreakRemoved
            default:
                breakRemoved = currentSlot == storedNamedSlot ? storedBreakRemoved : false
            }
            onSaveNamedSlot(currentSlot, breakRemoved, otOut)
            return
        }
        if allowsOvernight {
            // RULEBOOK 1.46.0: a finish before the start is overnight; only blank or equal times are refused.
            if let message = overnightTimesError(start: startText, end: endText) {
                errorMessage = message
                return
            }
        } else if endMinutes <= startMinutes, !Self.keepsStoredOvernight(
            start: startText, end: endText, policy: policy, referenceDay: rulebookDay, noteDays: noteDays, initialChoice: initialChoice
        ) {
            errorMessage = "Choose an end time after the start time."
            return
        }
        // RULEBOOK 1.13.0 §8 `customHoursBreakWarning`: confirm before saving custom hours that cover the unpaid break
        // while Unpaid break is on. Pay is unchanged either way.
        if showsBreakControls && breakApplies && !breakWarningConfirmed,
           let warning = CanonicalBusinessEngine.customHoursBreakWarning(
               on: rulebookDay,
               policy: policy,
               workStartTime: startText,
               workEndTime: endText,
               isBreakRemoved: !breakIncluded
           ) {
            breakWarningMessage = warning
            // Feedback guide §4 `warningShown`: the unpaid-break warning stops this save (haptic only).
            Feedback.play(.warningShown)
            return
        }
        guard let otOut = validatedOtMultiplier() else { return }
        onSave(startText, endText, !breakIncluded, otOut)
    }

    /// The overtime rate Save hands back (`.some(nil)` = the organisation's); nil when the rate is refused, with
    /// `errorMessage` set.
    private func validatedOtMultiplier() -> Double?? {
        guard allowsOtMultiplierOverride else { return .some(nil) }
        // RULEBOOK 1.29.0 §25 `overtimeMultiplierValidationError`: 1–3 in 0.25 steps, or the organisation's (nil).
        if otRate != initialOtRate, let message = CanonicalBusinessEngine.overtimeMultiplierValidationError(otRate) {
            errorMessage = message
            return nil
        }
        return .some(otRate)
    }
}

// MARK: - Overtime rate sheet (docs/design/booking-ui 3.6)

/// The figures of one rate, read from the probe re-run at that rate: `payrollMultipliedHours` (clock hours → paid
/// hours) and the booking's paid total.
private struct OvertimeRateFigure: Equatable {
    let multiplied: RulebookMultipliedHours?
    let totalPaidHours: Double
}

/// One overtime rate: nil `value` is the organisation's rate (stored as no override), anything else a custom rate.
/// The organisation rate and an equal custom value stay two different options.
private struct OvertimeRateOption: Identifiable {
    let value: Double?
    let title: String
    let figure: OvertimeRateFigure?

    var id: String { value.map { "custom-\($0)" } ?? "org" }

    func matches(_ rate: Double) -> Bool {
        guard let value else { return false }
        return abs(value - rate) < 0.0001
    }

    func isSelected(_ current: Double?) -> Bool {
        guard let current else { return value == nil }
        return matches(current)
    }

    /// "4h → 6h" (overtime clock hours → paid hours at this rate).
    var figureLine: String {
        guard let figure, let multiplied = figure.multiplied, multiplied.clockHours > 0.005 else { return "No overtime" }
        return "\(ScheduleCoverageFormat.hours(multiplied.clockHours))h → \(ScheduleCoverageFormat.hours(multiplied.paidHours))h"
    }
}

/// Every rate the old menu offered: the organisation rate, then each custom step (and an older stored rate).
/// "Use" sets the same `otMultiplierOverride` value the old Picker set.
private struct OvertimeRateSheet: View {
    let organization: OvertimeRateOption
    let organizationLabel: String
    let customOptions: [OvertimeRateOption]
    let overtimeSummary: String
    let onUse: (Double?) -> Void
    let onClose: () -> Void

    @State private var picked: Double?

    init(
        organization: OvertimeRateOption,
        organizationLabel: String,
        customOptions: [OvertimeRateOption],
        overtimeSummary: String,
        initial: Double?,
        onUse: @escaping (Double?) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.organization = organization
        self.organizationLabel = organizationLabel
        self.customOptions = customOptions
        self.overtimeSummary = overtimeSummary
        self.onUse = onUse
        self.onClose = onClose
        _picked = State(initialValue: initial)
    }

    private var pickedOption: OvertimeRateOption {
        guard let picked else { return organization }
        return customOptions.first { $0.matches(picked) } ?? organization
    }

    private var useTitle: String {
        let option = pickedOption
        if let total = option.figure?.totalPaidHours {
            return "Use \(option.title) · \(CanonicalBusinessEngine.bookingHoursCountText(total) ?? "\(ScheduleCoverageFormat.hours(total)) hours")"
        }
        return "Use \(option.title)"
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top, spacing: 12) {
                        PPIconTile(symbol: "bolt.fill", family: .trade, size: 40)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Overtime rate")
                                .font(.system(.title3, design: .rounded))
                                .fontWeight(.bold)
                            Text(overtimeSummary)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                                .font(.footnote.weight(.bold))
                                .foregroundStyle(.secondary)
                                .frame(width: 30, height: 30)
                                .background(PPColor.well, in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close")
                        .accessibilityIdentifier("operativeCustomHours.rateSheet.close")
                    }

                    organisationCard

                    Text("OR A CUSTOM RATE FOR THIS BOOKING")
                        .font(.footnote.weight(.semibold))
                        .tracking(0.8)
                        .foregroundStyle(.secondary)

                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                        ForEach(customOptions) { option in
                            customCell(option)
                        }
                    }

                    Label("Signed timesheets keep their figures. Only this booking is re-priced.", systemImage: "info.circle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(PPMetrics.screenGutter)
                .padding(.top, 8)
            }
            PPBottomActionBar(
                title: useTitle,
                isEnabled: true,
                accessibilityIdentifier: "operativeCustomHours.rateSheet.use",
                action: { onUse(picked) }
            )
        }
        .background(PPColor.page.ignoresSafeArea())
    }

    private var organisationCard: some View {
        let selected = picked == nil
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return Button {
            picked = nil
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(organizationLabel)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("From Org settings · follows any future change")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(organization.figureLine)
                        .font(.footnote.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(PPChipTone.amber.ink)
                }
                Spacer(minLength: 8)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? PPColor.brand : Color.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PPColor.card, in: shape)
            .overlay(shape.strokeBorder(selected ? PPColor.brand : PPBookingColor.cardBorder, lineWidth: selected ? 1.5 : 0.5))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("operativeCustomHours.rateSheet.org")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func customCell(_ option: OvertimeRateOption) -> some View {
        let selected = option.isSelected(picked) && picked != nil
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return Button {
            picked = option.value
        } label: {
            VStack(spacing: 3) {
                Text(option.title)
                    .font(.headline)
                    .monospacedDigit()
                Text(option.figureLine)
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .opacity(0.85)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .foregroundStyle(selected ? Color.white : Color.primary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .background(selected ? PPBookingColor.selected : PPColor.card, in: shape)
            .overlay(shape.strokeBorder(PPBookingColor.cardBorder, lineWidth: selected ? 0 : 0.5))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("operativeCustomHours.rateSheet.\(option.id)")
        .accessibilityLabel("Rate \(option.title), \(option.figureLine)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - Unpaid break warning sheet (docs/design/booking-ui 3.7)

/// The two answers to the lunch warning (`customHoursBreakWarning`). View state only: which fields a save writes is
/// unchanged (`BookingWritePatch.changedLabourFields`).
enum UnpaidBreakWarningChoice: Equatable {
    case keepBreak
    case payFullDay

    /// 1.33.1 owner decision: the highlighted (blue) default is "Keep the break" (it was "Pay the full day").
    static let highlighted: UnpaidBreakWarningChoice = .keepBreak

    /// The Unpaid break toggle after this choice. "Keep the break" never changes it, so a booking's stored
    /// `isBreakRemoved` is saved as stored unless the person picks "Pay the full day" (guardrail 7).
    func breakIncluded(after current: Bool) -> Bool {
        switch self {
        case .keepBreak: return current
        case .payFullDay: return false
        }
    }
}

/// Replaces the "Unpaid break" alert. The body is the rulebook's `customHoursBreakWarning` text; the buttons only
/// report the choice, and the sheet's owner runs it once this sheet has gone (as the old alert did).
private struct UnpaidBreakWarningSheet: View {
    let message: String
    let startText: String
    let endText: String
    let workStart: Int
    let workEnd: Int
    let breakStart: Int?
    let breakEnd: Int?
    let breakMinutes: Int
    let payFullDayHours: Double
    let keepBreakHours: Double
    let onPayFullDay: () -> Void
    let onKeepBreak: () -> Void
    let onGoBack: () -> Void

    private func clock(_ minutes: Int) -> String {
        BookingHMTimePickerSupport.format(hour: minutes / 60, minute: minutes % 60)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                PPIconTile(symbol: "exclamationmark.triangle.fill", family: .alert, size: 44, lifted: true)
                Text("HEADS UP")
                    .font(.caption.weight(.bold))
                    .tracking(1.1)
                    .foregroundStyle(PPColor.danger)
                Text("This booking runs through lunch")
                    .font(.system(.title2, design: .rounded))
                    .fontWeight(.bold)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text(message)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                miniTimeline

                // 1.33.1 owner decision: "Keep the break" is the default — first and highlighted (blue).
                Button(action: onKeepBreak) {
                    choiceLabel(
                        title: "Keep the break",
                        subtitle: "\(breakMinutes) mins deducted, as set",
                        hours: keepBreakHours,
                        prominent: UnpaidBreakWarningChoice.highlighted == .keepBreak
                    )
                }
                .buttonStyle(PPPressableButtonStyle())
                .accessibilityIdentifier("operativeCustomHours.breakWarning.save")

                Button(action: onPayFullDay) {
                    choiceLabel(
                        title: "Pay the full day",
                        subtitle: "Turns off the unpaid break for this booking",
                        hours: payFullDayHours,
                        prominent: UnpaidBreakWarningChoice.highlighted == .payFullDay
                    )
                }
                .buttonStyle(PPPressableButtonStyle())
                .accessibilityIdentifier("operativeCustomHours.breakWarning.payFullDay")

                Button(action: onGoBack) {
                    Text("Go back and change the hours")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(PPColor.brand)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("operativeCustomHours.breakWarning.back")
            }
            .padding(PPMetrics.screenGutter)
            .padding(.top, 10)
        }
        .background(PPColor.page.ignoresSafeArea())
    }

    /// Navy strip: the booked span with the unpaid-break span (`ScheduleHoursTimelineSupport.breakRange`) in red.
    private var miniTimeline: some View {
        VStack(alignment: .leading, spacing: 8) {
            PPOnNavyEyebrow(text: "The day")
            GeometryReader { geo in
                let width = geo.size.width
                let span = CGFloat(max(1, workEnd - workStart))
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.22))
                    if let breakStart, let breakEnd, breakEnd > breakStart {
                        let left = CGFloat(breakStart - workStart) / span * width
                        let w = max(4, CGFloat(breakEnd - breakStart) / span * width)
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(Color(ppHex: 0xFF5A60))
                            .frame(width: w)
                            .offset(x: left)
                    }
                }
            }
            .frame(height: 12)
            HStack {
                Text(startText)
                Spacer(minLength: 8)
                if let breakStart, let breakEnd {
                    Text("\(clock(breakStart)) – \(clock(breakEnd)) unpaid")
                        .foregroundStyle(Color(ppHex: 0xFF8A8F))
                }
                Spacer(minLength: 8)
                Text(endText)
            }
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.white)
        }
        .padding(14)
        .background(PPNavyBackdrop())
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func choiceLabel(title: String, subtitle: String, hours: Double, prominent: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.footnote)
                    .opacity(0.85)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Text("\(ScheduleCoverageFormat.hours(hours))h")
                .font(.headline)
                .monospacedDigit()
        }
        .foregroundStyle(prominent ? Color.white : Color.primary)
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
        .background {
            if prominent {
                shape.fill(PPBookingColor.primaryGradient)
            } else {
                shape.fill(PPColor.card)
            }
        }
        .overlay(shape.strokeBorder(prominent ? Color.clear : PPBookingColor.cardBorder, lineWidth: 0.5))
        .contentShape(shape)
    }
}

// MARK: - Edit booking options for a labour booking

/// What Edit booking shows for a labour (`bookings`) booking, the same from Scheduling and Daily Overview (both show the
/// PAYE line for a PAYE operative): the break
/// controls, breakdown, footer and overtime rate for every person (RULEBOOK 1.29.0 §25: the rate applies to PAYE
/// bookings too), with the PAYE note added for a PAYE operative. Hiding the controls for PAYE also opened the sheet
/// with the break off, so Save rewrote `isBreakRemoved = true` on a booking nobody changed.
/// 1.33.1: what Edit booking (Scheduling) writes onto the booking it opened, for the times, break and rate on the
/// sheet — the mapping the inline save closures had, moved here unchanged so a test can hold it. The store then writes
/// only the fields that differ (`BookingWritePatch.changedLabourFields` / `changedManagerFields`, RULEBOOK §1).
/// RULEBOOK 1.160.0 §4.3 `editSlotSave` (owner 23 Dec): a booking saved without changing its hours keeps its stored slot,
/// start, finish and "No unpaid break"; only a real change is written. `openedTimes` is
/// `OperativeCustomHoursSheet.openingTimes` for the same booking (`openedTimes(storedTimeSlot:…)`); nil means the times
/// on Save are the person's own (custom hours).
enum ScheduleBookingEditSave {
    /// Whether the times on Save are the ones the sheet opened on (never when the caller has no opened times).
    static func timesUntouched(start: String, end: String, openedTimes: (start: String, end: String)?) -> Bool {
        guard let openedTimes else { return false }
        return openedTimes.start == start && openedTimes.end == end
    }

    /// RULEBOOK 1.160.0 §4.3 (owner 23 Dec) `editSlotSave`: the hours a Save on the start and finish wheels writes. Times
    /// left as the sheet opened them are the booking's own slot, sent with its stored times (a slot with no chip opens on
    /// the day's default times, which must not be written). Any other times are Custom.
    private static func hoursOnWheels(
        _ stored: RulebookEditSlotStored,
        start: String,
        end: String,
        isBreakRemoved: Bool,
        openedTimes: (start: String, end: String)?
    ) -> RulebookEditSlotSave? {
        guard timesUntouched(start: start, end: end, openedTimes: openedTimes) else {
            return CanonicalBusinessEngine.editSlotSave(
                chip: .custom,
                stored: stored,
                start: start,
                end: end,
                isBreakRemoved: isBreakRemoved,
                openedTimes: openedTimes
            )
        }
        // Evening / Overtime have no chip: the caller keeps the slot and times, with the break on screen.
        guard let chip = CanonicalBusinessEngine.rulebookSlot(stored.timeSlot) else { return nil }
        var own = (start: start, end: end)
        if let storedStart = stored.workStartTime, !storedStart.isEmpty, let storedEnd = stored.workEndTime, !storedEnd.isEmpty {
            own = (start: storedStart, end: storedEnd)
        }
        return CanonicalBusinessEngine.editSlotSave(
            chip: chip,
            stored: stored,
            start: own.start,
            end: own.end,
            isBreakRemoved: isBreakRemoved,
            fullDayBreakRemoved: isBreakRemoved,
            openedTimes: own
        )
    }

    /// `editSlotSave` for a slot chip. The wheels show a named slot's own window, so its times are never "changed";
    /// Full day picked on an Evening / Overtime booking is another slot.
    private static func hoursForChip(_ stored: RulebookEditSlotStored, slot: TimeSlot, isBreakRemoved: Bool) -> RulebookEditSlotSave? {
        guard let chip = CanonicalBusinessEngine.rulebookSlot(slot.rawValue) else { return nil }
        return CanonicalBusinessEngine.editSlotSave(
            chip: chip,
            stored: stored,
            start: stored.workStartTime ?? "",
            end: stored.workEndTime ?? "",
            isBreakRemoved: isBreakRemoved,
            fullDayBreakRemoved: isBreakRemoved,
            timesChanged: CanonicalBusinessEngine.rulebookSlot(stored.timeSlot) != chip
        )
    }

    private static func storedHours(_ booking: Booking) -> RulebookEditSlotStored {
        RulebookEditSlotStored(
            collection: "bookings",
            timeSlot: booking.timeSlot.rawValue,
            workStartTime: booking.workStartTime,
            workEndTime: booking.workEndTime,
            isBreakRemoved: booking.isBreakRemoved
        )
    }

    private static func storedHours(_ booking: ManagerSiteBooking) -> RulebookEditSlotStored {
        RulebookEditSlotStored(
            collection: "managerSiteBookings",
            timeSlot: booking.timeSlot.rawValue,
            workStartTime: booking.workStartTime,
            workEndTime: booking.workEndTime,
            isBreakRemoved: booking.isBreakRemoved
        )
    }

    /// Hours not changed: the four fields stay as stored, so the store writes none of them.
    private static func apply(_ hours: RulebookEditSlotSave, to booking: inout Booking) {
        guard hours.hoursChanged else { return }
        booking.timeSlot = TimeSlot.fromStored(hours.timeSlot) ?? booking.timeSlot
        booking.workStartTime = hours.workStartTime
        booking.workEndTime = hours.workEndTime
        booking.isBreakRemoved = hours.isBreakRemoved
    }

    private static func apply(_ hours: RulebookEditSlotSave, to booking: inout ManagerSiteBooking) {
        guard hours.hoursChanged else { return }
        booking.timeSlot = ManagerTimeSlot.fromStored(hours.timeSlot) ?? booking.timeSlot
        booking.workStartTime = hours.workStartTime
        booking.workEndTime = hours.workEndTime
        booking.isBreakRemoved = hours.isBreakRemoved
    }

    static func labour(
        _ booking: Booking,
        start: String,
        end: String,
        isBreakRemoved: Bool,
        otMultiplierOverride: Double?,
        openedTimes: (start: String, end: String)? = nil,
        now: Date = Date()
    ) -> Booking {
        var updated = booking
        if let hours = hoursOnWheels(storedHours(booking), start: start, end: end, isBreakRemoved: isBreakRemoved, openedTimes: openedTimes) {
            apply(hours, to: &updated)
        } else {
            // No chip for the stored slot, or the script did not answer: untouched times keep the slot and times.
            if !timesUntouched(start: start, end: end, openedTimes: openedTimes) {
                updated.timeSlot = .customHours
                updated.workStartTime = start
                updated.workEndTime = end
            }
            updated.isBreakRemoved = isBreakRemoved
        }
        updated.otMultiplierOverride = otMultiplierOverride
        updated.updatedAt = now
        return updated
    }

    static func managerSite(
        _ booking: ManagerSiteBooking,
        start: String,
        end: String,
        isBreakRemoved: Bool,
        openedTimes: (start: String, end: String)? = nil,
        now: Date = Date()
    ) -> ManagerSiteBooking {
        var updated = booking
        if let hours = hoursOnWheels(storedHours(booking), start: start, end: end, isBreakRemoved: isBreakRemoved, openedTimes: openedTimes) {
            apply(hours, to: &updated)
        } else {
            if !timesUntouched(start: start, end: end, openedTimes: openedTimes) {
                updated.timeSlot = .customHours
                updated.workStartTime = start
                updated.workEndTime = end
            }
            updated.isBreakRemoved = isBreakRemoved
        }
        updated.updatedAt = now
        return updated
    }

    /// Owner 23 Nov: a named slot (Full day, or the stored AM / PM) chosen on Edit booking (`editSlotSave`). The stored
    /// slot keeps its stored times (Save unchanged changes nothing); another named slot is written as the scheduling
    /// wizard writes it, the slot with no clock times (`OperativeDayBookingChoice.legacy`).
    static func labourNamedSlot(
        _ booking: Booking,
        slot: TimeSlot,
        isBreakRemoved: Bool,
        otMultiplierOverride: Double?,
        now: Date = Date()
    ) -> Booking {
        var updated = booking
        if let hours = hoursForChip(storedHours(booking), slot: slot, isBreakRemoved: isBreakRemoved) {
            apply(hours, to: &updated)
        } else {
            if booking.timeSlot != slot {
                updated.timeSlot = slot
                updated.workStartTime = nil
                updated.workEndTime = nil
            }
            updated.isBreakRemoved = isBreakRemoved
        }
        updated.otMultiplierOverride = otMultiplierOverride
        updated.updatedAt = now
        return updated
    }

    /// `labourNamedSlot` for a manager schedule booking (`ManagerTimeSlot`).
    static func managerSiteNamedSlot(
        _ booking: ManagerSiteBooking,
        slot: TimeSlot,
        isBreakRemoved: Bool,
        now: Date = Date()
    ) -> ManagerSiteBooking {
        var updated = booking
        if let hours = hoursForChip(storedHours(booking), slot: slot, isBreakRemoved: isBreakRemoved) {
            apply(hours, to: &updated)
        } else {
            let managerSlot = managerTimeSlot(slot)
            if booking.timeSlot != managerSlot {
                updated.timeSlot = managerSlot
                updated.workStartTime = nil
                updated.workEndTime = nil
            }
            updated.isBreakRemoved = isBreakRemoved
        }
        updated.updatedAt = now
        return updated
    }

    /// RULEBOOK 1.160.0 §4.3: the times Edit booking opened on, for the booking whose unchanged Save comes back through
    /// the wheels: custom hours (no other chip stands for it) and the slots with no chip (`openedTimesForChiplessSlot`).
    /// Nil for Full day / AM / PM, whose unchanged Save comes back through its own chip.
    static func openedTimes(
        storedTimeSlot: String,
        policy: OrgPayrollTimePolicy,
        referenceDay: Date,
        initialChoice: OperativeDayBookingChoice?
    ) -> (start: String, end: String)? {
        if CanonicalBusinessEngine.rulebookSlot(storedTimeSlot) == .custom {
            return OperativeCustomHoursSheet.openingTimes(policy: policy, referenceDay: referenceDay, initialChoice: initialChoice)
        }
        return openedTimesForChiplessSlot(
            storedTimeSlot: storedTimeSlot,
            policy: policy,
            referenceDay: referenceDay,
            initialChoice: initialChoice
        )
    }

    /// The times Edit booking opened on, for a stored slot the sheet shows no chip for (Evening, Overtime, unknown — and
    /// every named slot when the rulebook script does not answer, `rulebookSlot` nil): passed as `openedTimes` so an
    /// unchanged save keeps the booking exactly as stored (the 1.33.1 guard). Nil for custom hours and, while the script
    /// answers, for Full day / AM / PM, which save through the slot chips (`withSlotChoice`).
    static func openedTimesForChiplessSlot(
        storedTimeSlot: String,
        policy: OrgPayrollTimePolicy,
        referenceDay: Date,
        initialChoice: OperativeDayBookingChoice?
    ) -> (start: String, end: String)? {
        guard CanonicalBusinessEngine.rulebookSlot(storedTimeSlot) == nil else { return nil }
        return OperativeCustomHoursSheet.openingTimes(policy: policy, referenceDay: referenceDay, initialChoice: initialChoice)
    }

    /// Whether a save of custom hours asks about leave on that day: only when a start or a finish other than the stored one
    /// is saved. A change of the break or the rate alone, or nothing changed, asks nothing.
    static func asksAboutLeave(
        _ booking: Booking, saved: Booking, start: String, end: String
    ) -> Bool {
        guard !BookingWritePatch.changedLabourFields(from: booking, to: saved).isEmpty else { return false }
        guard booking.timeSlot == .customHours else { return false }
        return start != booking.workStartTime || end != booking.workEndTime
    }

    static func asksAboutLeave(
        _ booking: ManagerSiteBooking, saved: ManagerSiteBooking, start: String, end: String
    ) -> Bool {
        guard !BookingWritePatch.changedManagerFields(from: booking, to: saved).isEmpty else { return false }
        guard booking.timeSlot == .customHours else { return false }
        return start != booking.workStartTime || end != booking.workEndTime
    }

    /// The manager schedule slot for a labour slot (custom hours for anything not named).
    static func managerTimeSlot(_ slot: TimeSlot) -> ManagerTimeSlot {
        switch slot {
        case .morning: return .morning
        case .afternoon: return .afternoon
        case .fullDay: return .fullDay
        default: return .customHours
        }
    }

    /// The labour slot a manager schedule slot reads as, for the Edit booking slot chips.
    static func labourTimeSlot(_ slot: ManagerTimeSlot) -> TimeSlot {
        switch slot {
        case .morning: return .morning
        case .afternoon: return .afternoon
        case .fullDay: return .fullDay
        case .customHours: return .customHours
        }
    }
}

extension View {
    /// "Booking not saved" with why, for a screen whose Edit booking sheet closes before the save answers.
    func bookingNotSavedAlert(_ message: Binding<String?>, title: String = "Booking not saved") -> some View {
        alert(
            title,
            isPresented: Binding(
                get: { message.wrappedValue != nil },
                set: { if !$0 { message.wrappedValue = nil } }
            )
        ) {
            Button("OK", role: .cancel) { message.wrappedValue = nil }
                .accessibilityIdentifier("bookingEdit.saveRefused.ok")
        } message: {
            Text(message.wrappedValue ?? "")
        }
    }

    /// The same for a screen whose Edit booking sheet closes on Save: SwiftUI drops an alert asked for while a sheet is
    /// up or still closing, so the message waits until nothing covers the screen (`screenCovered`), then for the time
    /// `BookingConflictGate` gives a closing sheet.
    func bookingNotSavedAlert(
        _ message: Binding<String?>, screenCovered: Bool, title: String = "Booking not saved"
    ) -> some View {
        modifier(BookingNotSavedOnceUncovered(message: message, screenCovered: screenCovered, title: title))
    }
}

struct BookingNotSavedOnceUncovered: ViewModifier {
    @Binding var message: String?
    let screenCovered: Bool
    var title = "Booking not saved"
    @State private var shown: String?

    /// Why, after the booking it is about ("Sam Lee, 7 Nov 2026"): a slow refusal can show after another booking's sheet.
    static func text(_ message: String, person: String, day: Date) -> String {
        "\(person), \(ScheduleConflictRow.dayTitle(day))\n\(message)"
    }

    /// The message to show now: none while the screen is covered or another one is being read.
    nonisolated static func due(message: String?, shown: String?, screenCovered: Bool) -> String? {
        screenCovered || shown != nil ? nil : message
    }

    func body(content: Content) -> some View {
        let due = Self.due(message: message, shown: shown, screenCovered: screenCovered)
        content
            .bookingNotSavedAlert($shown, title: title)
            .task(id: due) {
                guard let due else { return }
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard !Task.isCancelled else { return }
                shown = due
                message = nil
            }
    }
}

struct LabourBookingEditOptions: Equatable {
    let showsBreakControls: Bool
    let showsBreakdown: Bool
    let showsFooterNote: Bool
    let showsPayeNote: Bool
    let allowsOtMultiplierOverride: Bool

    /// The options for this booking's person: PAYE on the booking's day (`isPaye`).
    static func forOperative(booking: Booking, operatives: [Operative], users: [AppUser]) -> LabourBookingEditOptions {
        forOperative(isPaye: isPaye(booking, operatives: operatives, users: users))
    }

    /// Whether the booking's operative is PAYE on the booking's day: the roster account with the operative's email,
    /// read through `AppUser.employmentType(on:)` (`employmentTypeOnDay`). False when no account matches.
    static func isPaye(_ booking: Booking, operatives: [Operative], users: [AppUser]) -> Bool {
        // A booking saved under a users id (no Operatives-list row, web Book labour #262) is that account's.
        if operatives.first(where: { $0.id == booking.operativeId }) == nil,
           let account = AccountLabourBooking.account(forOperativeId: booking.operativeId, users: users) {
            return account.employmentType(on: booking.date) == .paye
        }
        guard let operative = operatives.first(where: { $0.id == booking.operativeId }) else { return false }
        let email = operative.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard let user = users.first(where: {
            $0.email.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == email
        }) else { return false }
        return user.employmentType(on: booking.date) == .paye
    }

    static func forOperative(isPaye: Bool) -> LabourBookingEditOptions {
        LabourBookingEditOptions(
            showsBreakControls: true,
            showsBreakdown: true,
            showsFooterNote: true,
            showsPayeNote: isPaye,
            allowsOtMultiplierOverride: true
        )
    }
}
