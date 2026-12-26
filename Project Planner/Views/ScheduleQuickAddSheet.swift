//
//  ScheduleQuickAddSheet.swift
//  Project Planner
//
//  Empty week-overview cell: Full day / AM / PM / Custom, clocks from the shared halves.
//

import SwiftUI

struct ScheduleQuickAddSheet: View {
    let personName: String
    let day: Date
    let policy: OrgPayrollTimePolicy
    let clocks: ScheduleQuickAddClocks?
    let existingPaidHours: Double
    /// RULEBOOK 1.39.0 `bookingShortfall`: the person's existing bookings that day (`ScheduleWeekGrid.coverageRows`).
    let existingCoverageRows: [[String: Any]]
    let showsNotes: Bool
    /// RULEBOOK 1.41.0 §5: the second argument is the bookings Replace removes (empty unless Replace was chosen).
    let onSave: (ScheduleQuickAddDraft, [RulebookBookingReplaceRef]) async -> String?
    let onCancel: () -> Void
    /// RULEBOOK 1.16.0 `bookingLeaveConflicts` for the draft as it stands (purple rows to tick or drop).
    let leaveConflicts: (ScheduleQuickAddDraft) -> [BookingConflictItem]

    @State private var slot: Slot = .fullDay
    @State private var conflictDecisions: [String: BookingConflictDecision] = [:]
    @State private var customStart: Int
    @State private var customEnd: Int
    @State private var notes = ""
    @State private var errorMessage: String?
    @State private var isSaving = false

    init(
        personName: String,
        day: Date,
        policy: OrgPayrollTimePolicy,
        clocks: ScheduleQuickAddClocks?,
        existingPaidHours: Double,
        existingCoverageRows: [[String: Any]] = [],
        showsNotes: Bool,
        onSave: @escaping (ScheduleQuickAddDraft, [RulebookBookingReplaceRef]) async -> String?,
        onCancel: @escaping () -> Void,
        leaveConflicts: @escaping (ScheduleQuickAddDraft) -> [BookingConflictItem] = { _ in [] }
    ) {
        self.leaveConflicts = leaveConflicts
        self.personName = personName
        self.day = day
        self.policy = policy
        self.clocks = clocks
        self.existingPaidHours = existingPaidHours
        self.existingCoverageRows = existingCoverageRows
        self.showsNotes = showsNotes
        self.onSave = onSave
        self.onCancel = onCancel
        // RULEBOOK 1.13.1 §4.3: Saturday and Sunday are custom hours only (`allowedTimeSlotsOnDay`), opened on that
        // day's window (`weekendCustomHoursDefault`).
        let offered = CanonicalBusinessEngine.allowedTimeSlots(on: day)
        if offered.contains(.fullDay) {
            let start = clocks.flatMap { ManagerScheduleInterval.parseMinutes($0.fullDay.start) } ?? (7 * 60 + 30)
            let end = clocks.flatMap { ManagerScheduleInterval.parseMinutes($0.fullDay.end) } ?? (16 * 60)
            _customStart = State(initialValue: start)
            _customEnd = State(initialValue: end)
        } else {
            let prefill = CanonicalBusinessEngine.customHoursPrefill(on: day, policy: policy)
            _slot = State(initialValue: .custom)
            _customStart = State(initialValue: ManagerScheduleInterval.parseMinutes(prefill.start) ?? (7 * 60 + 30))
            _customEnd = State(initialValue: ManagerScheduleInterval.parseMinutes(prefill.end) ?? (16 * 60))
        }
    }

    private var offeredSlots: [RulebookBookingSlot] { CanonicalBusinessEngine.allowedTimeSlots(on: day) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(day.formatted(Date.FormatStyle(timeZone: OrganizationRulebookContext.timeZone).weekday(.wide).day().month(.abbreviated)))
                        .font(.system(size: 12))
                        .foregroundStyle(ProjectWorksRevampColors.muted)
                    slotPicker
                    if slot == .custom {
                        customClocks
                    }
                    if let clocks {
                        breakdown(clocks: clocks)
                    }
                    if showsNotes {
                        notesField
                    }
                    leaveConflictSection
                    if let errorMessage {
                        Text(errorMessage)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(ProjectWorksRevampColors.requiredPillFg)
                    }
                    saveButton
                }
                .padding(18)
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Quick Add")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                        .accessibilityIdentifier("scheduleQuickAdd.cancel")
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
        }
    }

    private var slotPicker: some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionLabel("Slot")
            // RULEBOOK 1.20.0 §4.3 `allowedTimeSlotsOnDay`: Monday–Friday is Full day or Custom; no AM / PM chip is
            // hard-coded — each chip shows only when the rulebook offers it.
            if offeredSlots.contains(.fullDay) || offeredSlots.contains(.am) || offeredSlots.contains(.pm) {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        if offeredSlots.contains(.fullDay) {
                            slotChip(.fullDay, title: "Full day", range: clocks?.fullDay.label)
                        }
                        if offeredSlots.contains(.am) {
                            slotChip(.morning, title: "AM", range: clocks?.morning.label)
                        }
                    }
                    HStack(spacing: 8) {
                        if offeredSlots.contains(.pm) {
                            slotChip(.afternoon, title: "PM", range: clocks?.afternoon.label)
                        }
                        slotChip(.custom, title: "Custom", range: nil)
                    }
                }
            } else {
                slotChip(.custom, title: "Custom", range: nil)
            }
            WeekendBookingNoteView(day: day, policy: policy)
        }
    }

    private func slotChip(_ choice: Slot, title: String, range: String?) -> some View {
        let selected = slot == choice
        return Button {
            slot = choice
            errorMessage = nil
        } label: {
            VStack(spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(range ?? "Set times")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(selected ? ProjectWorksRevampColors.blue : ProjectWorksRevampColors.ink)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(selected ? ProjectWorksRevampColors.blueTint : ProjectWorksRevampColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(selected ? ProjectWorksRevampColors.blue : ProjectWorksRevampColors.border, lineWidth: selected ? 1.5 : 0.5)
            )
        }
        .accessibilityIdentifier("scheduleQuickAdd.\(choice.identifier)")
        .buttonStyle(.plain)
        .disabled(clocks == nil && choice != .custom)
    }

    private var customClocks: some View {
        HStack(spacing: 8) {
            // RULEBOOK §37 (point 100): quarter hours, 00:00 to 23:45, as Book labour. They went in half hours.
            timeMenu(title: "Start", minutes: $customStart, allowedRange: BookLabourClockWheels.startRange(end: customEnd))
            timeMenu(title: "End", minutes: $customEnd, allowedRange: BookLabourClockWheels.endRange(start: customStart, end: customEnd))
        }
    }

    private func timeMenu(title: String, minutes: Binding<Int>, allowedRange: ClosedRange<Int>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title.uppercased())
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(ProjectWorksRevampColors.muted)
            Menu {
                ForEach(BookLabourClockWheels.offered(in: allowedRange), id: \.self) { minute in
                    Button(ScheduleWeekGrid.clockText(minute)) {
                        minutes.wrappedValue = minute
                        errorMessage = nil
                    }
                }
            } label: {
                Text(ScheduleWeekGrid.clockText(minutes.wrappedValue))
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(ProjectWorksRevampColors.ink)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(ProjectWorksRevampColors.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
                    )
            }
            .accessibilityIdentifier("scheduleQuickAdd.\(title.lowercased())")
        }
    }

    private func breakdown(clocks: ScheduleQuickAddClocks) -> some View {
        let range = selectedRange(clocks)
        let timeSlot = selectedTimeSlot
        let probe = Booking(
            operativeId: UUID(),
            projectId: UUID(),
            date: day,
            timeSlot: timeSlot,
            bookedBy: "",
            workStartTime: range.start,
            workEndTime: range.end
        )
        let paid = probe.paidBookedHours(policy: policy)
        let total = existingPaidHours + paid
        // RULEBOOK 1.39.0 `bookingShortfall` (review 11 Nov): how much of the day's working time the existing bookings
        // and this one leave unbooked, by coverage (lunch window excluded) — never paid hours; none on a day paid every
        // hour at a multiplier. Replaces "Missing to standard day" (the weekday paid day).
        let shortfall = CanonicalBusinessEngine.bookingShortfall(
            on: day, bookings: existingCoverageRows + [CanonicalBusinessEngine.shortfallRow(probe)], fallbackPolicy: policy
        )
        // RULEBOOK 1.62.0 §4.3 `bookingHoursBreakdownDays`: Normal hours / Overtime / Total paid hours for this slot and
        // its times (saved with the break kept), the same text as web. Replaces the 1.18.0 per-day rows and the 1.39.0
        // explanation.
        let hoursBreakdown = CanonicalBusinessEngine.hoursBreakdown(
            on: [day],
            timeSlot: timeSlot.rawValue,
            start: range.start,
            end: range.end,
            isBreakRemoved: false,
            fallbackPolicy: policy
        )
        return VStack(alignment: .leading, spacing: 6) {
            sectionLabel("Hours breakdown")
            VStack(alignment: .leading, spacing: 4) {
                if let hoursBreakdown {
                    HoursBreakdownCardView(breakdown: hoursBreakdown)
                }
                breakdownLine("Existing booked", value: "\(ScheduleCoverageFormat.hours(existingPaidHours))h", color: ProjectWorksRevampColors.muted)
                breakdownLine("New booking", value: "\(ScheduleCoverageFormat.hours(paid))h", color: ProjectWorksRevampColors.activeGreen)
                breakdownLine("Total booked", value: "\(ScheduleCoverageFormat.hours(total))h", color: ProjectWorksRevampColors.ink)
                if let shortfall {
                    breakdownLine(shortfall.label, value: shortfall.value, color: ProjectWorksRevampColors.upcomingAmber)
                        .accessibilityIdentifier("booking.shortfall")
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ProjectWorksRevampColors.surface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
            )
        }
    }

    private func breakdownLine(_ title: String, value: String, color: Color) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(color)
            Spacer()
            Text(value)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(color)
        }
    }

    private var notesField: some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionLabel("Notes")
            TextField("Notes", text: $notes, axis: .vertical)
                .lineLimit(2...4)
                .font(.system(size: 14))
                .padding(10)
                .background(ProjectWorksRevampColors.surface)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(ProjectWorksRevampColors.border, lineWidth: 0.5)
                )
                .accessibilityIdentifier("scheduleQuickAdd.notes")
        }
    }

    /// The draft the Save button would send, for the leave check (nil without working hours).
    private var currentDraft: ScheduleQuickAddDraft? {
        guard let clocks else { return nil }
        let range = selectedRange(clocks)
        return ScheduleQuickAddDraft(timeSlot: selectedTimeSlot, workStart: range.start, workEnd: range.end, notes: nil)
    }

    private var conflictRows: [BookingConflictItem] {
        currentDraft.map(leaveConflicts) ?? []
    }

    @ViewBuilder
    private var leaveConflictSection: some View {
        let rows = conflictRows
        if !rows.isEmpty {
            InlineBookingConflicts(rows: rows, decisions: $conflictDecisions)
        }
    }

    private var saveButton: some View {
        Button {
            guard !isSaving else { return }
            let rows = conflictRows
            guard BookingConflictResolution.resolved(rows, decisions: conflictDecisions) else {
                errorMessage = CanonicalBusinessEngine.bookingConflictsHeading
                return
            }
            if !BookingConflictResolution.droppedPersonDays(rows, decisions: conflictDecisions).isEmpty {
                // The only day was dropped: nothing is booked.
                onCancel()
                return
            }
            guard let clocks else {
                errorMessage = "Working hours are not available."
                return
            }
            let range = selectedRange(clocks)
            guard slot != .custom || customEnd > customStart else {
                errorMessage = "Choose an end time after the start time."
                return
            }
            let trimmed = notes.trimmingCharacters(in: .whitespacesAndNewlines)
            let draft = ScheduleQuickAddDraft(
                timeSlot: selectedTimeSlot,
                workStart: range.start,
                workEnd: range.end,
                notes: showsNotes && !trimmed.isEmpty ? trimmed : nil
            )
            let replaces = BookingConflictResolution.choices(rows, decisions: conflictDecisions).allReplaced
            isSaving = true
            errorMessage = nil
            Task {
                let message = await onSave(draft, replaces)
                isSaving = false
                if let message {
                    errorMessage = message
                }
            }
        } label: {
            Text(isSaving ? "Saving…" : "Save")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .background(clocks == nil ? ProjectWorksRevampColors.disabledFill : ProjectWorksRevampColors.blueFill)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .accessibilityIdentifier("scheduleQuickAdd.save")
        .buttonStyle(.plain)
        .disabled(clocks == nil || isSaving)
    }

    private var selectedTimeSlot: TimeSlot {
        switch slot {
        case .fullDay: return .fullDay
        case .morning: return .morning
        case .afternoon: return .afternoon
        case .custom: return .customHours
        }
    }

    private func selectedRange(_ clocks: ScheduleQuickAddClocks) -> ScheduleClockRange {
        switch slot {
        case .fullDay: return clocks.fullDay
        case .morning: return clocks.morning
        case .afternoon: return clocks.afternoon
        case .custom:
            return ScheduleClockRange(
                start: ScheduleWeekGrid.clockText(customStart),
                end: ScheduleWeekGrid.clockText(customEnd)
            )
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .tracking(0.8)
    }

    private enum Slot {
        case fullDay, morning, afternoon, custom

        var identifier: String {
            switch self {
            case .fullDay: return "fullDay"
            case .morning: return "am"
            case .afternoon: return "pm"
            case .custom: return "custom"
            }
        }
    }
}
