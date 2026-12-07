//
//  OrganisationInvoicingSettingsView.swift
//  Project Planner
//

import SwiftUI

struct OrganisationInvoicingSettingsView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject private var smartCache: SmartCacheService
    @Environment(\.dismiss) private var dismiss

    @State private var draft: OrganizationInvoicingSettings = .default
    @State private var baseline: OrganizationInvoicingSettings = .default
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var didLoad = false
    /// RULEBOOK 1.32.0 §4.5: the unsaved PAYE payday pick (nil: unchanged), saved by this screen's main Save.
    @State private var paydayPick: Int?

    private var isDirty: Bool { draft != baseline || paydayPick != nil }

    /// The saved PAYE payday of the open organisation (`payePayday`), nil when none is set.
    private var savedPayePayday: Int? {
        CanonicalBusinessEngine.payePayday(OvertimeOrganizationDocument.document(firebaseBackend.currentOrganization))
    }

    static let payePaydayNotSavedMessage = "The PAYE payday was not saved. Check your connection and press Save again."

    /// `validateInvoicingSettings` on the draft, shown inline (e.g. run 1 must end by the 27th).
    private var inlineValidationError: String? {
        guard didLoad, draft != baseline else { return nil }
        return CanonicalBusinessEngine.validateInvoicingSettings(draft.canonicalInvoicingSettings())
    }

    /// The run active today (`activePaymentRunSummary`, organisation zone) and its pay day
    /// (`paymentRunPayDate`) for the draft settings.
    private var currentRunLine: String? {
        guard let run = CanonicalBusinessEngine.activePaymentRunSummary(draft) else { return nil }
        let span = "\(CanonicalBusinessEngine.formatPaymentRunDay(run.startDayKey)) – \(CanonicalBusinessEngine.formatPaymentRunDay(run.endDayKey))"
        let period = CanonicalDayWindow(startDayKey: run.startDayKey, endDayKey: run.endDayKey)
        guard let payDay = CanonicalBusinessEngine.paymentRunPayDate(draft, period: period) else {
            return "Current run: \(span) · pay date not set"
        }
        return "Current run: \(span) · Paid on \(CanonicalBusinessEngine.formatPaymentRunDay(payDay))"
    }

    private var showsMonthCoverage: Bool {
        CanonicalBusinessEngine.paymentRunShowsMonthCoverage(draft.canonicalInvoicingSettings()) == true
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                atAGlanceCard

                numberedStep(
                    1,
                    title: "How you run pay",
                    description: "Pick how your pay periods are set up."
                )
                VStack(spacing: 10) {
                    paymentRunModeButton(
                        title: "Set payment run date ranges",
                        description: "Two runs a month on fixed days of the month.",
                        example: "e.g. 1st–15th and 16th–31st",
                        mode: .dateRanges
                    )
                    paymentRunModeButton(
                        title: "Choose recurring timeframe",
                        description: "A weekly run, paid in arrears for the previous week.",
                        example: "e.g. Monday to Sunday, paid Friday",
                        mode: .recurringTimeframe
                    )
                }
                .padding(.bottom, 4)

                numberedStep(
                    2,
                    title: "Pay periods",
                    description: draft.paymentRunMode == .dateRanges
                        ? "Both runs together must cover days 1–31 with no gaps or overlaps, e.g. run 1: 1–15, run 2: 16–31."
                        : "The working week each payment covers."
                )
                SettingsHubChrome.card {
                    if draft.paymentRunMode == .dateRanges {
                        let ranges = editorRanges
                        ForEach(Array(ranges.enumerated()), id: \.offset) { index, item in
                            if index > 0 {
                                SettingsHubChrome.divider()
                            }
                            paymentRunRangeRow(index: index, item: item)
                        }
                        if showsMonthCoverage {
                            PaymentRunMonthStrip(days: coverageDays)
                                .padding(.vertical, 12)
                        }
                    } else {
                        dayMenuRow(title: "Start day", selection: $draft.recurringRunStartDay)
                        dayMenuRow(title: "End day", selection: $draft.recurringRunEndDay)
                        Text(draft.recurringRunDisplaySummary)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color.primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(PPColor.well)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .padding(.bottom, 12)
                    }
                }

                numberedStep(3, title: "Pay day", description: "When operatives are paid for each run.")
                SettingsHubChrome.card {
                    paymentDateModePicker
                        .padding(.vertical, 12)

                    if draft.paymentDateMode == .specificDates {
                        ForEach(0..<2, id: \.self) { index in
                            monthDayMenuRow(
                                title: "Payment date \(index + 1)",
                                day: draft.paymentDates.indices.contains(index) ? draft.paymentDates[index] : 0
                            ) { day in
                                setPaymentDate(at: index, day: day)
                            }
                        }
                    } else {
                        dayMenuRow(
                            title: "Recurring payment date",
                            selection: Binding(
                                get: { draft.recurringPaymentDay },
                                set: { setRecurringPaymentDay($0) }
                            ),
                            prefix: "Every "
                        )
                        .padding(.bottom, 8)
                    }
                }

                timesheetSubmissionSection

                // RULEBOOK 1.78.0 §4.5: the line manager sign-off reminder, saved by this screen's main Save.
                lineManagerReminderSection

                numberedStep(
                    6,
                    title: "Note to operatives",
                    description: "Shown on operative timesheet pages. Add anything specific, e.g. submit price work by Thursday."
                )
                SettingsHubChrome.card {
                    TextEditor(text: $draft.noteToUsers)
                        .accessibilityIdentifier("organisationInvoicingSettings.textEditor")
                        .frame(minHeight: 120)
                        .font(.subheadline)
                        .padding(.vertical, 8)
                }

                // RULEBOOK 1.32.0 §4.5: the PAYE payday is part of this screen's draft and saved by its main Save.
                numberedStep(
                    7,
                    title: "PAYE payday",
                    description: CanonicalBusinessEngine.overtimeText(
                        "PAYE_PAYDAY_HELP",
                        fallback: "The day of the month PAYE staff are paid. A change applies from the next payrun."
                    )
                )
                SettingsHubChrome.card {
                    payePaydaySection
                }

                if errorMessage == nil, let inlineValidationError {
                    Text(inlineValidationError)
                        .foregroundStyle(PPColor.danger)
                        .font(.subheadline.weight(.semibold))
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ProjectWorksRevampColors.requiredPillBg)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .padding(.bottom, 8)
                        .accessibilityIdentifier("organisationInvoicingSettings.validation")
                }

                if let errorMessage {
                    Text(errorMessage)
                        .foregroundStyle(PPColor.danger)
                        .font(.subheadline.weight(.semibold))
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(ProjectWorksRevampColors.requiredPillBg)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .padding(.bottom, 8)
                }

            }
            .padding(16)
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle("Payment runs & timesheets")
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .safeAreaInset(edge: .bottom) {
            SettingsStickySaveBar(title: "Save", isDirty: isDirty, isSaving: isSaving, isOnline: smartCache.isOnline) {
                Task { await save() }
            }
        }
        .settingsUnsavedLeave(isDirty: isDirty) {
            draft = baseline
            paydayPick = nil
            dismiss()
        }
        .onAppear {
            guard !didLoad else { return }
            draft = firebaseBackend.currentOrganization?.settings.invoicing ?? .default
            ensureTwoDateRanges()
            draft.refreshRecurringSummaryFromDays()
            adoptTimesheetRowsFromScript()
            baseline = draft
            didLoad = true
        }
        .onChange(of: firebaseBackend.currentOrganization?.settings.invoicing) { _, server in
            // §4: keep an unsaved draft; follow the server only while nothing has been changed here.
            guard didLoad, !isSaving, draft == baseline, let server else { return }
            draft = server
            ensureTwoDateRanges()
            draft.refreshRecurringSummaryFromDays()
            adoptTimesheetRowsFromScript()
            baseline = draft
        }
        .onChange(of: savedPayePayday) { _, saved in
            // The live payday now equals the unsaved pick (this Save, or another device): nothing left to save.
            if let saved, saved == paydayPick {
                paydayPick = nil
                if errorMessage == Self.payePaydayNotSavedMessage { errorMessage = nil }
            }
        }
        .onChange(of: draft.paymentRunMode) { _, mode in
            if mode == .recurringTimeframe {
                draft.paymentDateMode = .recurringDate
                draft.refreshRecurringSummaryFromDays()
            } else {
                draft.paymentDateMode = .specificDates
                ensureTwoDateRanges()
            }
            adoptTimesheetRowsFromScript()
        }
        .onChange(of: draft.recurringRunStartDay) { _, _ in
            draft.refreshRecurringSummaryFromDays()
        }
        .onChange(of: draft.recurringRunEndDay) { _, _ in
            draft.refreshRecurringSummaryFromDays()
        }
    }

    /// RULEBOOK 1.32.0 §4.5: the PAYE payday — the current payrun (`payePayrunPeriod`), any dated change
    /// (`payePaydayHistory`), the banner while none is set (`payePaydayBanner`) and the pick, saved by the main Save.
    /// This screen is reached from the admin-only Organisation Settings Hub, so the viewer is an admin.
    @ViewBuilder
    private var payePaydaySection: some View {
        let org = OvertimeOrganizationDocument.document(firebaseBackend.currentOrganization)
        let today = OrganizationRulebookContext.dayKey(Date())
        let saved = CanonicalBusinessEngine.payePayday(org)
        let current = CanonicalBusinessEngine.payePayrunPeriod(org, dayKey: today)
        let pending = CanonicalBusinessEngine.payePaydayHistory(org).filter { $0.effectiveFrom > today }.last
        let banner = CanonicalBusinessEngine.payePaydayBanner(
            organization: org,
            loaded: firebaseBackend.currentOrganization != nil,
            viewerIsAdmin: true
        )
        let shown = paydayPick ?? saved
        VStack(alignment: .leading, spacing: 10) {
            if let banner {
                PayePaydayBannerText(text: banner)
            }
            Text(current.map { CanonicalBusinessEngine.payePayrunLabel($0) } ?? "No PAYE payday set.")
                .font(.subheadline)
            if let pending {
                Text("Changes to day \(pending.day) from \(CanonicalBusinessEngine.formatPayePayrunDay(pending.effectiveFrom)).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            // Owner bug 24 Nov ("PAYE payday still does not set", iPhone): the day is picked from an inline grid of
            // the 31 days, as on web (`PayePaydayCard`), never a 33-item menu. On a small phone that menu opened
            // just above the sticky Save bar, had to be scrolled, and a tap could miss it or close it without
            // choosing (the iPhone 16e screen checks A04 / A04b failed that way: no menu, or the drop tap ignored).
            // Each day sets `paydayPick` directly; the line above reads the live pick (`paydayPick ?? saved`).
            HStack {
                Text(CanonicalBusinessEngine.overtimeText("PAYE_PAYDAY_CONTROL_LABEL", fallback: "Set PAYE payday"))
                    .font(.body)
                Spacer()
                Text(shown.map { "Day \($0)" } ?? "Not set")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(PPColor.brand)
                    .accessibilityIdentifier("payePayday.picker")
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 7), spacing: 4) {
                ForEach(1...31, id: \.self) { day in
                    let selected = shown == day
                    Button {
                        pickPayePayday(day, saved: saved)
                    } label: {
                        Text("\(day)")
                            .font(.subheadline.weight(.semibold))
                            .monospacedDigit()
                            .frame(maxWidth: .infinity, minHeight: 36)
                            .foregroundStyle(selected ? Color.white : Color.primary)
                            .background(selected ? PPColor.brand : PPColor.well)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(firebaseBackend.currentOrganization == nil)
                    .accessibilityLabel("Day \(day)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .accessibilityIdentifier("payePayday.day.\(day)")
                }
            }
            .accessibilityIdentifier("payePayday.grid")
            if paydayPick != nil {
                // Drops the unsaved pick: back to the saved payday, or to Not set when none is saved.
                Button {
                    paydayPick = nil
                } label: {
                    Text(saved.map { "Keep Day \($0)" } ?? "Clear — leave Not set")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(PPColor.brand)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("payePayday.dropPick")
            }
            if let shown, shown >= 29 {
                Text("In shorter months the payday is the last day of the month.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if paydayPick != nil {
                Text("Press Save to apply it from the next PAYE payrun.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 12)
    }

    /// RULEBOOK 1.32.0 §4.5: the unsaved PAYE payday pick — nil when the saved payday is picked again (unchanged).
    private func pickPayePayday(_ day: Int, saved: Int?) {
        paydayPick = Self.payePaydayPick(day, saved: saved)
    }

    /// The pick after choosing `day` from the menu: nil when it is the saved payday (nothing to save).
    static func payePaydayPick(_ day: Int, saved: Int?) -> Int? {
        saved == day ? nil : day
    }

    /// After Save: the pick stays (with an error) unless the organisation now reads back that payday.
    static func payePaydayPickAfterSave(picked: Int?, readBack: Int?) -> (pick: Int?, failed: Bool) {
        guard let picked else { return (nil, false) }
        return readBack == picked ? (nil, false) : (picked, true)
    }

    @ViewBuilder
    private func paymentRunRangeRow(index: Int, item: PaymentRunDateRange) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom, spacing: 10) {
                Text("Run \(index + 1)")
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(minWidth: 52, minHeight: 28)
                    .background(index == 0 ? PaymentRunStripPalette.run1 : PaymentRunStripPalette.run2)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                monthDayMenuRow(title: "Start day", day: item.startDay) { day in
                    setRangeDay(at: index, isStart: true, day: day)
                }
                monthDayMenuRow(title: "End day", day: item.endDay) { day in
                    setRangeDay(at: index, isStart: false, day: day)
                }
            }
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private func paymentRunModeButton(
        title: String,
        description: String,
        example: String,
        mode: PaymentRunConfigurationMode
    ) -> some View {
        let selected = draft.paymentRunMode == mode
        Button {
            draft.paymentRunMode = mode
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? PPColor.brand : Color.secondary)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .multilineTextAlignment(.leading)
                    Text(description)
                        .font(.subheadline)
                        .foregroundStyle(Color.secondary)
                        .multilineTextAlignment(.leading)
                    Text(example)
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 12)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(selected ? PPColor.brand.opacity(0.08) : PPColor.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(selected ? PPColor.brand.opacity(0.35) : Color.clear, lineWidth: 1)
            )
        }
        .accessibilityIdentifier("organisationInvoicingSettings.\(AccessibilityID.token(title))")
        .buttonStyle(.plain)
    }

    private var editorRanges: [PaymentRunDateRange] {
        Array(draft.paymentRunDateRanges.prefix(2))
    }

    private var coverageDays: [PaymentRunMonthCoverage.Day] {
        PaymentRunMonthCoverage.days(in: editorRanges.map {
            CanonicalBusinessEngine.CanonicalPaymentRunRange(startDay: $0.startDay, endDay: $0.endDay)
        })
    }

    private var glanceLines: [String] {
        let current = currentRunLine.map { [$0] } ?? []
        if draft.paymentRunMode == .dateRanges {
            return editorRanges.enumerated().map { index, range in
                let span = ordinalSpan(start: range.startDay, end: range.endDay)
                let pay = draft.paymentDateMode == .specificDates ? paidOn(index) : "pay date not set"
                return "Run \(index + 1): work from the \(span), \(pay)"
            } + current
        }
        let week = "Weekly in arrears: \(draft.recurringRunStartDay.title) to \(draft.recurringRunEndDay.title) of the previous week"
        if draft.paymentDateMode == .recurringDate {
            return [week, "Paid every \(draft.recurringPaymentDay.title)"] + current
        }
        let dates = draft.paymentDates
            .map { PaymentRunDateRange.clampDay($0) }
            .filter { (1...31).contains($0) }
            .compactMap { ordinalDay($0) }
        let paid = dates.isEmpty ? "dates not set" : dates.map { "the \($0)" }.joined(separator: " and ")
        return [week, "Paid on \(paid)"] + current
    }

    private var atAGlanceCard: some View {
        SettingsHubChrome.card {
            VStack(alignment: .leading, spacing: 6) {
                Text("At a glance")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color.secondary)
                    .padding(.top, 12)
                ForEach(Array(glanceLines.enumerated()), id: \.offset) { _, line in
                    HStack(alignment: .top, spacing: 8) {
                        Circle()
                            .fill(PPColor.brand)
                            .frame(width: 6, height: 6)
                            .padding(.top, 6)
                        Text(line)
                            .font(.body)
                            .foregroundStyle(Color.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text("Set your pay periods first, then the pay day. Warnings can use the end of the pay period for detection.")
                    .font(.footnote)
                    .foregroundStyle(Color.secondary)
                    .padding(.bottom, 12)
            }
        }
    }

    private func numberedStep(_ step: Int, title: String, description: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(step)")
                .font(.footnote.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(PPColor.brand)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.bold))
                    .foregroundStyle(Color.primary)
                Text(description)
                    .font(.subheadline)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 18)
        .padding(.bottom, 8)
    }

    private var paymentDateModePicker: some View {
        let recurringRun = draft.paymentRunMode == .recurringTimeframe
        return HStack(spacing: 6) {
            dateModeButton("Set payment date/s", mode: .specificDates, enabled: !recurringRun)
            dateModeButton("Recurring payment date", mode: .recurringDate, enabled: recurringRun)
        }
        .padding(3)
        .background(PPColor.well)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityIdentifier("organisationInvoicingSettings.dateMode")
    }

    private func dateModeButton(_ title: String, mode: PaymentDateConfigurationMode, enabled: Bool) -> some View {
        let selected = draft.paymentDateMode == mode
        return Button {
            guard enabled else { return }
            draft.paymentDateMode = mode
        } label: {
            Text(title)
                .font(.footnote.weight(.semibold))
                .multilineTextAlignment(.center)
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(selected ? PPColor.card : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }

    private func ensureTwoDateRanges() {
        guard draft.paymentRunMode == .dateRanges else { return }
        if draft.paymentRunDateRanges.count >= 2 {
            draft.paymentRunDateRanges = Array(draft.paymentRunDateRanges.prefix(2))
            return
        }
        if draft.paymentRunDateRanges.isEmpty {
            draft.paymentRunDateRanges = [
                PaymentRunDateRange(startDay: 1, endDay: 15),
                PaymentRunDateRange(startDay: 16, endDay: 31),
            ]
        } else {
            draft.paymentRunDateRanges.append(PaymentRunDateRange(startDay: 16, endDay: 31))
        }
    }

    private func setRangeDay(at index: Int, isStart: Bool, day: Int) {
        var ranges = draft.paymentRunDateRanges
        while ranges.count <= index {
            ranges.append(PaymentRunDateRange(startDay: index == 0 ? 1 : 16, endDay: index == 0 ? 15 : 31))
        }
        let clamped = PaymentRunDateRange.clampDay(day)
        if isStart {
            ranges[index].startDay = clamped
        } else {
            ranges[index].endDay = clamped
        }
        draft.paymentRunDateRanges = Array(ranges.prefix(2))
    }

    private func ordinalDay(_ day: Int) -> String? {
        let text = CanonicalBusinessEngine.monthDayOrdinal(day)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    private func ordinalSpan(start: Int, end: Int) -> String {
        guard let startText = ordinalDay(start), let endText = ordinalDay(end) else { return "not set" }
        return "\(startText)–\(endText)"
    }

    private func paidOn(_ index: Int) -> String {
        guard draft.paymentDates.indices.contains(index), let text = ordinalDay(draft.paymentDates[index]) else {
            return "pay date not set"
        }
        return "paid on the \(text)"
    }

    @ViewBuilder
    private func monthDayMenuRow(title: String, day: Int, onSelect: @escaping (Int) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color.secondary)
            Menu {
                ForEach(1...31, id: \.self) { option in
                    Button(ordinalDay(option) ?? "\(option)") { onSelect(option) }
                }
            } label: {
                HStack {
                    Text(ordinalDay(day) ?? "Select")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.primary)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(PPColor.page)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            .accessibilityIdentifier("organisationInvoicingSettings.\(AccessibilityID.token(title))")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func dayMenuRow(title: String, selection: Binding<RecurringPaymentDay>, prefix: String = "") -> some View {
        HStack {
            Text(title)
                .font(.body)
            Spacer()
            Menu {
                ForEach(RecurringPaymentDay.allCases) { day in
                    Button {
                        selection.wrappedValue = day
                    } label: {
                        Text("\(prefix)\(day.title)")
                    }
                        .accessibilityIdentifier("organisationInvoicingSettings.row.\(day.id).\(AccessibilityID.token(title))")
                }
            } label: {
                HStack(spacing: 6) {
                    Text("\(prefix)\(selection.wrappedValue.title)")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(PPColor.brand)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(PPColor.brand)
                }
            }
                .accessibilityIdentifier("organisationInvoicingSettings.\(AccessibilityID.token(title))2")
        }
    }

    /// Payment-day edits ask the script whether deadline and notify-at should move.
    private func setPaymentDate(at index: Int, day: Int) {
        var dates = draft.paymentDates.map { PaymentRunDateRange.clampDay($0) }
        let clamped = PaymentRunDateRange.clampDay(day)
        while dates.count <= index {
            dates.append(clamped)
        }
        dates[index] = clamped
        draft.paymentDates = Array(dates.prefix(2))
        var rows = draft.timesheetSubmission ?? []
        if !rows.indices.contains(index) {
            adoptTimesheetRowsFromScript()
            rows = draft.timesheetSubmission ?? []
        }
        guard rows.indices.contains(index),
              let next = CanonicalBusinessEngine.timesheetSubmissionAfterPaymentDayChange(rows[index], paymentDay: clamped) else {
            return
        }
        rows[index] = next
        draft.timesheetSubmission = rows
    }

    private func setRecurringPaymentDay(_ day: RecurringPaymentDay) {
        draft.recurringPaymentDay = day
        var rows = draft.timesheetSubmission ?? []
        if rows.isEmpty {
            adoptTimesheetRowsFromScript()
            rows = draft.timesheetSubmission ?? []
        }
        guard let current = rows.first,
              let next = CanonicalBusinessEngine.timesheetSubmissionAfterPaymentWeekdayChange(
                current,
                paymentWeekday: day.rawValue
              ) else {
            return
        }
        rows[0] = next
        draft.timesheetSubmission = rows
    }

    /// Reads deadline and notify-at from the script. A nil result leaves the draft unchanged.
    private func adoptTimesheetRowsFromScript() {
        guard let rows = CanonicalBusinessEngine.parseTimesheetSubmissionList(draft.timesheetSubmissionListInput()) else {
            return
        }
        draft.timesheetSubmission = rows
    }

    private func customiseTimesheet(
        at index: Int,
        _ update: (inout CanonicalBusinessEngine.CanonicalTimesheetSubmissionEntry) -> Void
    ) {
        var rows = draft.timesheetSubmission ?? []
        guard rows.indices.contains(index) else { return }
        update(&rows[index])
        rows[index].notifyCustomised = true
        draft.timesheetSubmission = rows
    }

    private func resetTimesheet(at index: Int) {
        if draft.paymentRunMode == .recurringTimeframe {
            guard let row = CanonicalBusinessEngine.defaultTimesheetSubmissionFromPaymentWeekday(
                draft.recurringPaymentDay.rawValue
            ) else { return }
            draft.timesheetSubmission = [row]
            return
        }
        let day = draft.normalizedPaymentDates.indices.contains(index) ? draft.normalizedPaymentDates[index] : 0
        guard let row = CanonicalBusinessEngine.defaultTimesheetSubmissionFromPaymentDay(day) else { return }
        var rows = draft.timesheetSubmission ?? []
        if rows.indices.contains(index) {
            rows[index] = row
        } else {
            rows.append(row)
        }
        draft.timesheetSubmission = rows
    }

    /// RULEBOOK 1.78.0 §4.5: item 5 — days before payday (1, 2, 3) for the line manager sign-off reminder at 08:00.
    /// A Menu of Buttons (not a Picker over a hand-made Binding, iOS #275).
    @ViewBuilder
    private var lineManagerReminderSection: some View {
        let days = draft.lineManagerReminderDaysBeforePayday
            ?? CanonicalBusinessEngine.parseLineManagerReminderDays(nil)
        numberedStep(
            5,
            title: CanonicalBusinessEngine.lineManagerReminderLabel,
            description: CanonicalBusinessEngine.lineManagerReminderHelp
        )
        SettingsHubChrome.card {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(CanonicalBusinessEngine.lineManagerReminderDaysLabel)
                        .font(.body)
                    Spacer()
                    Menu {
                        ForEach(CanonicalBusinessEngine.lineManagerReminderDaysOptions, id: \.self) { option in
                            Button(option == 1 ? "1 day" : "\(option) days") {
                                draft.lineManagerReminderDaysBeforePayday = option
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(days.map { $0 == 1 ? "1 day" : "\($0) days" } ?? "Select")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(Color.primary)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    .accessibilityIdentifier("organisationInvoicingSettings.lineManagerReminderDays")
                }
                if let days, let summary = CanonicalBusinessEngine.lineManagerReminderSummary(days) {
                    Text(summary)
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                }
                Text(CanonicalBusinessEngine.lineManagerReminderAdminNote)
                    .font(.footnote)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private var timesheetSubmissionSection: some View {
        let rows = draft.timesheetSubmission ?? []
        numberedStep(4, title: "Timesheet reminders", description: timesheetSectionIntro)
        SettingsHubChrome.card {
            VStack(alignment: .leading, spacing: 14) {
                if rows.isEmpty {
                    Text("Timesheet reminder times will appear when these payment settings can be read.")
                        .font(.footnote)
                        .foregroundStyle(Color.secondary)
                } else if draft.paymentRunMode == .recurringTimeframe, let row = rows.first {
                    timesheetRowEditor(index: 0, row: row, title: nil)
                } else {
                    ForEach(Array(rows.prefix(2).enumerated()), id: \.offset) { index, row in
                        if index > 0 {
                            SettingsHubChrome.divider()
                        }
                        timesheetRowEditor(index: index, row: row, title: "Run \(index + 1)")
                    }
                }
            }
            .padding(.vertical, 12)
        }
    }

    private var timesheetSectionIntro: String {
        if draft.paymentRunMode == .recurringTimeframe {
            return "Remind everyone who submits timesheets about the previous payment run. Defaults are 08:00 three days before payday, and close of play the day before."
        }
        return "One reminder per payment run. Changing the payment day refreshes these times unless you have customised that row."
    }

    @ViewBuilder
    private func timesheetRowEditor(
        index: Int,
        row: CanonicalBusinessEngine.CanonicalTimesheetSubmissionEntry,
        title: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title)
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .frame(minWidth: 52, minHeight: 28)
                    .background(index == 0 ? PaymentRunStripPalette.run1 : PaymentRunStripPalette.run2)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            Text(timesheetPaymentLabel(at: index))
                .font(.body.weight(.medium))
                .foregroundStyle(Color.primary)

            if draft.paymentRunMode == .recurringTimeframe {
                weekdayChoice(
                    title: "Timesheets to be submitted by",
                    selection: row.timesheetDeadlineWeekday
                ) { day in
                    customiseTimesheet(at: index) { $0.timesheetDeadlineWeekday = day }
                }
                clockChoice(
                    title: "Deadline time",
                    hour: row.timesheetDeadlineHour,
                    minute: row.timesheetDeadlineMinute
                ) { hour, minute in
                    customiseTimesheet(at: index) {
                        $0.timesheetDeadlineHour = hour
                        $0.timesheetDeadlineMinute = minute
                    }
                }
                weekdayChoice(
                    title: "When to send the notification",
                    selection: row.notifyWeekday
                ) { day in
                    customiseTimesheet(at: index) { $0.notifyWeekday = day }
                }
                clockChoice(
                    title: "Notification time",
                    hour: row.notifyHour,
                    minute: row.notifyMinute
                ) { hour, minute in
                    customiseTimesheet(at: index) {
                        $0.notifyHour = hour
                        $0.notifyMinute = minute
                    }
                }
            } else {
                let paymentDay = draft.normalizedPaymentDates.indices.contains(index)
                    ? draft.normalizedPaymentDates[index]
                    : 0
                monthDayChoice(
                    title: "Timesheets to be submitted by",
                    day: row.timesheetDeadlineDay,
                    enabled: paymentDay > 0
                ) { day in
                    customiseTimesheet(at: index) { $0.timesheetDeadlineDay = day }
                }
                clockChoice(
                    title: "Deadline time",
                    hour: row.timesheetDeadlineHour,
                    minute: row.timesheetDeadlineMinute,
                    enabled: paymentDay > 0
                ) { hour, minute in
                    customiseTimesheet(at: index) {
                        $0.timesheetDeadlineHour = hour
                        $0.timesheetDeadlineMinute = minute
                    }
                }
                monthDayChoice(
                    title: "When to send the notification",
                    day: row.notifyDay,
                    enabled: paymentDay > 0
                ) { day in
                    customiseTimesheet(at: index) { $0.notifyDay = day }
                }
                clockChoice(
                    title: "Notification time",
                    hour: row.notifyHour,
                    minute: row.notifyMinute,
                    enabled: paymentDay > 0
                ) { hour, minute in
                    customiseTimesheet(at: index) {
                        $0.notifyHour = hour
                        $0.notifyMinute = minute
                    }
                }
            }

            let preview = timesheetPreview(at: index, row: row)
            if !preview.isEmpty {
                Text(preview)
                    .font(.subheadline)
                    .foregroundStyle(Color.primary)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PPColor.page)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if row.notifyCustomised {
                Button("Reset to payment-day defaults") {
                    resetTimesheet(at: index)
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(PPColor.brand)
                .buttonStyle(.plain)
                .accessibilityIdentifier("organisationInvoicingSettings.resetTimesheet.\(index)")
            } else {
                Text("Auto-filled from the payment day. Edit to keep a custom pair.")
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func timesheetPaymentLabel(at index: Int) -> String {
        if draft.paymentRunMode == .recurringTimeframe {
            return "Paid every \(draft.recurringPaymentDay.title)"
        }
        let day = draft.normalizedPaymentDates.indices.contains(index) ? draft.normalizedPaymentDates[index] : 0
        return day > 0 ? "Paid on the \(ordinalDay(day) ?? "\(day)")" : "Set a payment date above"
    }

    private func timesheetPreview(
        at index: Int,
        row: CanonicalBusinessEngine.CanonicalTimesheetSubmissionEntry
    ) -> String {
        if draft.paymentRunMode == .recurringTimeframe {
            return CanonicalBusinessEngine.timesheetSubmissionNoticeCopy(
                CanonicalBusinessEngine.CanonicalTimesheetNoticeCopyInput(
                    mode: "recurring_timeframe",
                    deadlineWeekday: row.timesheetDeadlineWeekday,
                    paymentWeekday: draft.recurringPaymentDay.rawValue,
                    deadlineHour: row.timesheetDeadlineHour,
                    deadlineMinute: row.timesheetDeadlineMinute
                )
            ) ?? ""
        }
        let paymentDay = draft.normalizedPaymentDates.indices.contains(index) ? draft.normalizedPaymentDates[index] : 0
        return CanonicalBusinessEngine.timesheetSubmissionNoticeCopy(
            CanonicalBusinessEngine.CanonicalTimesheetNoticeCopyInput(
                mode: "date_ranges",
                deadlineDay: row.timesheetDeadlineDay,
                paymentDay: paymentDay,
                deadlineHour: row.timesheetDeadlineHour,
                deadlineMinute: row.timesheetDeadlineMinute
            )
        ) ?? ""
    }

    @ViewBuilder
    private func monthDayChoice(
        title: String,
        day: Int,
        enabled: Bool,
        onSelect: @escaping (Int) -> Void
    ) -> some View {
        choiceRow(title: title, value: day >= 1 && day <= 31 ? "\(day)" : "Select", enabled: enabled) {
            ForEach(1...31, id: \.self) { option in
                Button("\(option)") { onSelect(option) }
            }
        }
    }

    @ViewBuilder
    private func weekdayChoice(
        title: String,
        selection: String,
        onSelect: @escaping (String) -> Void
    ) -> some View {
        let current = RecurringPaymentDay(rawValue: selection)?.title ?? "Select"
        choiceRow(title: title, value: current, enabled: true) {
            ForEach(RecurringPaymentDay.allCases) { day in
                Button(day.title) { onSelect(day.rawValue) }
            }
        }
    }

    @ViewBuilder
    private func clockChoice(
        title: String,
        hour: Int,
        minute: Int,
        enabled: Bool = true,
        onSelect: @escaping (Int, Int) -> Void
    ) -> some View {
        let options = timesheetClockOptions(hour: hour, minute: minute)
        choiceRow(title: title, value: timesheetClockLabel(hour: hour, minute: minute), enabled: enabled) {
            ForEach(options, id: \.self) { total in
                Button(timesheetClockLabel(totalMinutes: total)) {
                    onSelect(total / 60, total % 60)
                }
            }
        }
    }

    @ViewBuilder
    private func choiceRow<MenuContent: View>(
        title: String,
        value: String,
        enabled: Bool,
        @ViewBuilder menu: () -> MenuContent
    ) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(Color.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Menu {
                menu()
            } label: {
                HStack(spacing: 6) {
                    Text(value)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(enabled ? PPColor.brand : Color.secondary)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(enabled ? PPColor.brand : Color.secondary)
                }
            }
            .disabled(!enabled)
        }
    }

    private func timesheetClockOptions(hour: Int, minute: Int) -> [Int] {
        var options = Array(stride(from: 0, through: 23 * 60 + 30, by: 30))
        let current = max(0, hour) * 60 + max(0, minute)
        if (0...23 * 60 + 59).contains(current), !options.contains(current) {
            options.append(current)
            options.sort()
        }
        return options
    }

    private func timesheetClockLabel(hour: Int, minute: Int) -> String {
        timesheetClockLabel(totalMinutes: hour * 60 + minute)
    }

    private func timesheetClockLabel(totalMinutes: Int) -> String {
        let hour24 = max(0, min(23, totalMinutes / 60))
        let minute = max(0, min(59, totalMinutes % 60))
        let hour12 = hour24 == 0 ? 12 : (hour24 > 12 ? hour24 - 12 : hour24)
        let suffix = hour24 >= 12 ? "PM" : "AM"
        return String(format: "%d:%02d %@", hour12, minute, suffix)
    }

    private func save() async {
        guard !isSaving else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        ensureTwoDateRanges()
        adoptTimesheetRowsFromScript()
        if let message = CanonicalBusinessEngine.validateInvoicingSettings(draft.canonicalInvoicingSettings()) {
            errorMessage = message
            return
        }
        if let paydayPick, let message = CanonicalBusinessEngine.payePaydayValidationError(paydayPick) {
            errorMessage = message
            return
        }

        do {
            let pickedPayday = paydayPick
            try await firebaseBackend.updateOrganizationInvoicingSettings(draft, payePayday: pickedPayday)
            await notificationService.refreshTimesheetSubmissionReminders()
            baseline = draft
            // Owner bug 23 Nov: the pick is cleared only once the organisation reads back that payday
            // (`payePayday`); otherwise it stays on screen with an error, never silently back to "Not set".
            let after = Self.payePaydayPickAfterSave(picked: pickedPayday, readBack: savedPayePayday)
            paydayPick = after.pick
            if after.failed {
                errorMessage = Self.payePaydayNotSavedMessage
            }
            Feedback.saved(!after.failed)
        } catch {
            errorMessage = error.localizedDescription
            Feedback.saved(false)
        }
    }
}

/// The PAYE payday banner (`payePaydayBanner`'s text), shown on Payment runs & timesheets and the Settings hub.
struct PayePaydayBannerText: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(PPColor.warningAmber)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(Color.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(PPColor.well)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("payePayday.banner")
    }
}

/// Colours for the payment-run strip. Light and dark values are the web `--blue`, `--ops`, and `--red` tokens.
private enum PaymentRunStripPalette {
    static let run1 = AppAdaptiveColor.dynamic(
        light: AppAdaptiveColor.rgb(30.0 / 255, 90.0 / 255, 168.0 / 255),
        dark: AppAdaptiveColor.rgb(76.0 / 255, 139.0 / 255, 230.0 / 255)
    )
    static let run2 = AppAdaptiveColor.dynamic(
        light: AppAdaptiveColor.rgb(11.0 / 255, 142.0 / 255, 128.0 / 255),
        dark: AppAdaptiveColor.rgb(52.0 / 255, 205.0 / 255, 187.0 / 255)
    )
    static let overlap = AppAdaptiveColor.dynamic(
        light: AppAdaptiveColor.rgb(210.0 / 255, 54.0 / 255, 54.0 / 255),
        dark: AppAdaptiveColor.rgb(255.0 / 255, 107.0 / 255, 107.0 / 255)
    )
    static let covered = AppAdaptiveColor.dynamic(
        light: AppAdaptiveColor.rgb(14.0 / 255, 148.0 / 255, 103.0 / 255),
        dark: AppAdaptiveColor.rgb(59.0 / 255, 203.0 / 255, 152.0 / 255)
    )
    static let hatch = AppAdaptiveColor.dynamic(
        light: AppAdaptiveColor.rgb(238.0 / 255, 242.0 / 255, 248.0 / 255),
        dark: AppAdaptiveColor.rgb(28.0 / 255, 40.0 / 255, 66.0 / 255)
    )
    static let gapBorder = AppAdaptiveColor.dynamic(
        light: AppAdaptiveColor.rgb(213.0 / 255, 220.0 / 255, 231.0 / 255),
        dark: AppAdaptiveColor.rgb(46.0 / 255, 61.0 / 255, 92.0 / 255)
    )
}

/// The 1–31 graphic from the web `MonthCoverage`. Membership is `normalizePaymentRunRange`
/// plus start ≤ day ≤ end. It does not wrap, and it is not the save gate.
enum PaymentRunMonthCoverage {
    enum DayState: Equatable {
        case run1
        case run2
        case overlap
        case gap
    }

    struct Day: Equatable {
        var day: Int
        var state: DayState
    }

    enum Legend: Equatable {
        case coveredOnce
        case issues(gaps: Int, overlaps: Int)

        var text: String {
            switch self {
            case .coveredOnce:
                return "✓ Every day covered once"
            case .issues(let gaps, let overlaps):
                var parts: [String] = []
                if gaps > 0 {
                    parts.append("\(gaps) day\(gaps == 1 ? "" : "s") not covered")
                }
                if overlaps > 0 {
                    parts.append("\(overlaps) day\(overlaps == 1 ? "" : "s") in both runs")
                }
                return parts.joined(separator: " · ")
            }
        }
    }

    static func days(in ranges: [CanonicalBusinessEngine.CanonicalPaymentRunRange]) -> [Day] {
        let normalized: [(Int, Int)?] = (0..<2).map { index in
            guard ranges.indices.contains(index) else { return nil }
            guard let range = CanonicalBusinessEngine.normalizePaymentRunRange(
                startDay: ranges[index].startDay,
                endDay: ranges[index].endDay
            ) else { return nil }
            return (range.startDay, range.endDay)
        }
        return (1...31).map { day in
            let one = contains(normalized[0], day)
            let two = contains(normalized[1], day)
            let state: DayState = one && two ? .overlap : one ? .run1 : two ? .run2 : .gap
            return Day(day: day, state: state)
        }
    }

    static func legend(for days: [Day]) -> Legend {
        let gaps = days.filter { $0.state == .gap }.count
        let overlaps = days.filter { $0.state == .overlap }.count
        if gaps == 0 && overlaps == 0 { return .coveredOnce }
        return .issues(gaps: gaps, overlaps: overlaps)
    }

    /// Linear, same as the web strip: a day is in the run only when start and end are set and start ≤ day ≤ end.
    private static func contains(_ range: (Int, Int)?, _ day: Int) -> Bool {
        guard let range, range.0 > 0, range.1 > 0 else { return false }
        return day >= range.0 && day <= range.1
    }
}

private struct PaymentRunMonthStrip: View {
    let days: [PaymentRunMonthCoverage.Day]
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        let columns = Array(
            repeating: GridItem(.flexible(), spacing: 4),
            count: horizontalSizeClass == .regular ? 31 : 16
        )
        let legend = PaymentRunMonthCoverage.legend(for: days)
        VStack(alignment: .leading, spacing: 10) {
            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(days, id: \.day) { item in
                    dayCell(item)
                }
            }
            .accessibilityHidden(true)
            HStack(spacing: 16) {
                legendSwatch(PaymentRunStripPalette.run1, title: "Run 1")
                legendSwatch(PaymentRunStripPalette.run2, title: "Run 2")
            }
            Text(legend.text)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(legend == .coveredOnce ? PaymentRunStripPalette.covered : PaymentRunStripPalette.overlap)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(PPColor.well)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func dayCell(_ item: PaymentRunMonthCoverage.Day) -> some View {
        Text("\(item.day)")
            .font(.system(size: 10.5, weight: .bold))
            .monospacedDigit()
            .foregroundStyle(item.state == .gap ? Color.secondary : Color.white)
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .background(cellBackground(item.state))
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .stroke(item.state == .gap ? PaymentRunStripPalette.gapBorder : Color.clear, lineWidth: 1.5)
            )
    }

    @ViewBuilder
    private func cellBackground(_ state: PaymentRunMonthCoverage.DayState) -> some View {
        switch state {
        case .run1:
            PaymentRunStripPalette.run1
        case .run2:
            PaymentRunStripPalette.run2
        case .overlap:
            PaymentRunStripPalette.overlap
        case .gap:
            ZStack {
                PPColor.card
                PaymentRunGapHatch()
            }
        }
    }

    private func legendSwatch(_ color: Color, title: String) -> some View {
        HStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(color)
                .frame(width: 10, height: 10)
            Text(title)
                .font(.footnote)
                .foregroundStyle(Color.primary)
        }
    }
}

private struct PaymentRunGapHatch: View {
    var body: some View {
        Canvas { context, size in
            let spacing: CGFloat = 6
            var x = -size.height
            while x < size.width + size.height {
                var path = Path()
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height, y: 0))
                context.stroke(path, with: .color(PaymentRunStripPalette.hatch), lineWidth: 3)
                x += spacing
            }
        }
        .allowsHitTesting(false)
    }
}

