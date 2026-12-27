//
//  PayrunSnapshotView.swift
//  Project Planner
//
//  RULEBOOK 1.33.0 §7 (owner decision 6 Nov "Payrun Snapshot: build it"): Weekly report → Payrun Snapshot (admins only,
//  `canOpenWeeklyReport`). A period picker (current PAYE period, current payment run period, custom range) and one row
//  per person with their Timesheet, Overtime, Expenses and Price work state — the same screen as web
//  `components/weekly-report/PayrunSnapshot.tsx`. Every period, row, label, colour tone and link target comes from
//  `payrunSnapshotPeriods`, `payrunSnapshotCustomPeriod`, `parsePayrunSnapshotSheet` and `payrunSnapshotRows`
//  (`Rulebook+PayrunSnapshot.swift`); this view only draws them. A cell opens the person's timesheet for that pay run,
//  or Users' Overtime / Expenses / Price work for that person and range. Read-only, nothing stored, no export. Online
//  only (it reads once on open).
//

import SwiftUI
import Combine

struct PayrunSnapshotView: View {
    // `let` stores, as `WeeklyReportView`: this screen must not re-render on every booking publish.
    let firebaseBackend: FirebaseBackend
    let userStore: UserStore
    let bookingStore: BookingStore
    let managerScheduleStore: ManagerScheduleStore
    let projectStore: ProjectStore
    let operativeStore: OperativeStore
    let notificationService: NotificationService

    @State private var kind = "paye"
    @State private var customStart = Date()
    @State private var customEnd = Date()
    @State private var inputs: PayrunSnapshotInputs?
    /// RULEBOOK 1.47.0 §8: each loaded sheet's stored draft, in the order of `inputs.sheets`, for its booking change.
    @State private var sheetDrafts: [TimesheetDraft?] = []
    /// RULEBOOK 1.188.0 §7 (148): whose sheet could not be read, and the sentence under those people's names (by person id).
    @State private var unreadPersonIds: [String] = []
    @State private var unreadNotes: [String: String] = [:]
    @State private var loadError: String?
    @State private var rows: [PayrunSnapshotRow] = []
    /// RULEBOOK §8 (pay strip, web #342): the rows label each person's employment type from their pay, so they show only
    /// when the pay of every person with a row is known.
    @State private var payGate = ReportPayGate(status: .ready, message: nil)
    @State private var opened: PayrunSnapshotLink?
    @State private var didPickDefault = false

    init(
        firebaseBackend: FirebaseBackend,
        userStore: UserStore,
        bookingStore: BookingStore,
        managerScheduleStore: ManagerScheduleStore,
        projectStore: ProjectStore,
        operativeStore: OperativeStore,
        notificationService: NotificationService
    ) {
        self.firebaseBackend = firebaseBackend
        self.userStore = userStore
        self.bookingStore = bookingStore
        self.managerScheduleStore = managerScheduleStore
        self.projectStore = projectStore
        self.operativeStore = operativeStore
        self.notificationService = notificationService
    }

    private var organization: [String: Any] { PayrunSnapshotPeople.organization(firebaseBackend.currentOrganization) }
    private var todayKey: String { OrganizationRulebookContext.dayKey(Date()) }
    private var periods: PayrunSnapshotPeriods {
        CanonicalBusinessEngine.payrunSnapshotPeriods(organization: organization, todayKey: todayKey)
    }

    /// The picked period (`payrunSnapshotCustomPeriod` for the custom range), or nil while it cannot be used.
    private func period(_ periods: PayrunSnapshotPeriods) -> PayrunSnapshotPeriod? {
        switch kind {
        case "paye": return periods.paye
        case "paymentRun": return periods.paymentRun
        default:
            return CanonicalBusinessEngine.payrunSnapshotCustomPeriod(
                start: OrganizationRulebookContext.dayKey(customStart),
                end: OrganizationRulebookContext.dayKey(customEnd)
            )
        }
    }

    var body: some View {
        let periods = self.periods
        let current = period(periods)
        let labels = CanonicalBusinessEngine.payrunSnapshotPeriodLabels
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PPGroupLabel(text: "Period")
                // Owner report 24 Nov: three squashed pills truncated the labels ("Current payment run p…") and the
                // unavailable one looked greyed out with no reason. One full-width row per period, its full label,
                // its own dates (or why it is not available), and a tick on the chosen one. UI only.
                PayrunSnapshotPeriodChooser(
                    options: [
                        .init(
                            id: "paye",
                            title: labels["paye"] ?? "Current PAYE period",
                            detail: periods.paye?.label ?? periods.payeMessage,
                            isEnabled: periods.paye != nil,
                            accessibilityIdentifier: "payrunSnapshot.period.paye"
                        ),
                        .init(
                            id: "paymentRun",
                            title: labels["paymentRun"] ?? "Current payment run period",
                            detail: periods.paymentRun?.label ?? periods.paymentRunMessage,
                            isEnabled: periods.paymentRun != nil,
                            accessibilityIdentifier: "payrunSnapshot.period.paymentRun"
                        ),
                        .init(
                            id: "custom",
                            title: labels["custom"] ?? "Custom range",
                            detail: "Choose a start and end date",
                            isEnabled: true,
                            accessibilityIdentifier: "payrunSnapshot.period.custom"
                        ),
                    ],
                    selection: kind,
                    onSelect: { kind = $0 }
                )
                if kind == "custom" {
                    PPGroupedCard {
                        DatePicker("Start", selection: $customStart, displayedComponents: .date)
                            .closesCalendarOnDayPick(customStart)
                            .environment(\.calendar, OrganizationRulebookContext.calendar)
                            .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .accessibilityIdentifier("payrunSnapshot.custom.start")
                        PPRowDivider()
                        DatePicker("End", selection: $customEnd, in: customStart..., displayedComponents: .date)
                            .closesCalendarOnDayPick(customEnd)
                            .environment(\.calendar, OrganizationRulebookContext.calendar)
                            .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .accessibilityIdentifier("payrunSnapshot.custom.end")
                    }
                    .padding(.top, 10)
                }
                Text(periodNote(current, periods: periods))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
                    .accessibilityIdentifier("payrunSnapshot.periodLabel")

                if let loadError {
                    VStack(spacing: 10) {
                        Text(loadError)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(PPColor.danger)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Retry") { Task { await load() } }
                            .font(.footnote.weight(.semibold))
                            .accessibilityIdentifier("payrunSnapshot.readsRetry")
                    }
                    .padding(.top, 12)
                } else if inputs == nil || payGate.status == .loading {
                    ProgressView("Loading…")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                } else if payGate.status == .failed {
                    VStack(spacing: 10) {
                        Text(payGate.message ?? PrivatePayOverlayReadiness.reportFailedMessage)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(PPColor.danger)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Retry") { userStore.retryPayProfiles() }
                            .font(.footnote.weight(.semibold))
                            .accessibilityIdentifier("payrunSnapshot.payRetry")
                    }
                    .padding(.top, 12)
                } else if current != nil {
                    PPGroupLabel(text: CanonicalBusinessEngine.payrunSnapshotText("PAYRUN_SNAPSHOT_LABEL", fallback: "Payrun Snapshot"))
                    if rows.isEmpty {
                        Text(CanonicalBusinessEngine.payrunSnapshotText("PAYRUN_SNAPSHOT_EMPTY_MESSAGE", fallback: "Nobody to show for this period."))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    LazyVStack(spacing: 10) {
                        ForEach(rows) { row in
                            PayrunSnapshotRowCard(row: row, columns: CanonicalBusinessEngine.payrunSnapshotColumns, unreadNote: unreadNotes[row.personId]) { link in
                                opened = link
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, PPMetrics.screenGutter)
            .padding(.bottom, 24)
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle(CanonicalBusinessEngine.payrunSnapshotText("PAYRUN_SNAPSHOT_LABEL", fallback: "Payrun Snapshot"))
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .task {
            // RULEBOOK 1.47.0 §8: the sheets' booking changes are read through the shared context (explicit stores here).
            SignedTimesheetChangeContext.shared.attach(
                firebaseBackend: firebaseBackend,
                bookingStore: bookingStore,
                managerScheduleStore: managerScheduleStore,
                operativeStore: operativeStore,
                projectStore: projectStore,
                userStore: userStore
            )
            await load()
        }
        .onChange(of: kind) { _, _ in recompute() }
        .onChange(of: customStart) { _, _ in recompute() }
        .onChange(of: customEnd) { _, _ in recompute() }
        // Roster pay arriving (or its readiness changing) relabels the rows (review of #240).
        .onReceive(userStore.$payOverlayVersion.dropFirst()) { _ in recompute() }
        .navigationDestination(item: $opened) { link in
            destination(link)
        }
    }

    private func periodNote(_ period: PayrunSnapshotPeriod?, periods: PayrunSnapshotPeriods) -> String {
        if let period {
            let note = CanonicalBusinessEngine.payrunSnapshotText("PAYRUN_SNAPSHOT_EMPLOYMENT_NOTE", fallback: "")
            return note.isEmpty ? period.label : "\(period.label) · \(note)"
        }
        switch kind {
        case "paye": return periods.payeMessage ?? ""
        case "paymentRun": return periods.paymentRunMessage ?? ""
        default: return CanonicalBusinessEngine.payrunSnapshotText("PAYRUN_SNAPSHOT_CUSTOM_INVALID_MESSAGE", fallback: "Choose a start and end date.")
        }
    }

    // MARK: Load and rows

    /// Reads everything once (web `loadPayrunSnapshotInputs`): every overtime request, review and report, every claim
    /// report, price work and expense item, and the timesheets of everyone on the roster under every id they go by.
    /// RULEBOOK 1.150.0 §7 (owner 23 Dec, D-Q1): when any of it could not be read there is no Snapshot; the message names
    /// the people (`reportReadsCheck`) and Retry reads it all again.
    private func load() async {
        if !didPickDefault {
            didPickDefault = true
            let periods = self.periods
            kind = periods.paye != nil ? "paye" : (periods.paymentRun != nil ? "paymentRun" : "custom")
            if let paye = periods.paye,
               let start = OrganizationRulebookContext.date(fromDayKey: paye.start),
               let end = OrganizationRulebookContext.date(fromDayKey: paye.end) {
                customStart = start
                customEnd = end
            }
        }
        loadError = nil
        let backend = firebaseBackend
        guard let organizationId = backend.currentOrganization?.firestoreDocumentId else {
            loadError = "The snapshot could not be loaded."
            return
        }
        let roster = RulebookPeople.roster(userStore.organizationUsers)
        let people = userStore.organizationUsers.map { user in
            ReportReads.Person(
                name: ReportReads.personName(user),
                userIds: RulebookPeople.ownerIds(for: user, roster: roster)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
        }
        async let overtime = backend.loadAllOvertimeRecords()
        async let claims = backend.loadPayrunSnapshotClaims()
        let timesheets = await ReportReads.timesheets(of: people) { userId in
            try await backend.readStoredTimesheets(organizationId: organizationId, userId: userId)
        }
        let records = try? await (overtime, claims)
        // 1.166.0: the bookings say which overtime reports are out of date.
        var bookingsFailed = await ReportReads.bookingsFailed(
            bookingStore: bookingStore, managerScheduleStore: managerScheduleStore
        )
        // 1.186.0 §7: nor is it made while the bookings, jobs, company settings or operatives have not come from the server.
        for list in [
            ReportReads.periodBookings(
                firebaseBackend: backend, bookingStore: bookingStore, managerScheduleStore: managerScheduleStore, from: Date()
            ),
            ReportReads.jobs(firebaseBackend: backend, projectStore: projectStore),
        ] where !bookingsFailed {
            bookingsFailed = await ReportReads.failed(list)
        }
        let settingsRead = await backend.refreshWarningDetectionFromServer()
        let operativesFailed = await ReportReads.failed(ReportReads.operatives(operativeStore: operativeStore))
        guard backend.currentOrganization?.firestoreDocumentId == organizationId else { return }
        let check = ReportReads.check(
            bookingsFailed: bookingsFailed, settingsFailed: !settingsRead, operativesFailed: operativesFailed,
            payFailedNames: ReportReads.employmentTypeUnreadNames(userStore.organizationUsers),
            timesheetsFailedNames: timesheets.failedNames, payrunRecordsFailed: records == nil
        )
        guard let (overtimeRecords, claimRecords) = records, check?.ready == true else {
            loadError = StoredDateReads.adding(
                to: check?.message ?? "The snapshot could not be loaded.",
                PayInputsLoad.bookingLists + PayeClaimKind.allCases.map(\.collection),
                organizationId: organizationId, also: timesheets.unreadDates
            )
            return
        }
        let sheetRows = backend.payrunSnapshotSheets(timesheets.documents)
        sheetDrafts = sheetRows.map(\.draft)
        unreadPersonIds = CanonicalBusinessEngine.payrunSnapshotUnreadPersonIds(
            sheets: sheetRows.map(\.sheet), organization: organization, todayKey: todayKey
        )
        inputs = PayrunSnapshotInputs(
            sheets: sheetRows.map(\.sheet),
            overtimeRequests: overtimeRecords.requests,
            overtimeReviews: overtimeRecords.reviews,
            overtimeReports: overtimeRecords.reports,
            payeClaimReports: claimRecords.reports,
            priceWork: claimRecords.priceWork,
            expenses: claimRecords.expenses
        )
        recompute()
    }

    /// `payrunSnapshotRows` for the picked period, with every booking as overtime inputs (the reports' out-of-date check).
    private func recompute() {
        guard let inputs, let current = period(periods) else {
            rows = []
            payGate = ReportPayGate(status: .ready, message: nil)
            return
        }
        let jobs = projectStore.projects + projectStore.smallWorks
        let bookings = OvertimeBookingInputs.withJobs(
            bookingStore.bookings.map { OvertimeBookingInputs.labour($0) }
                + managerScheduleStore.managerSiteBookings.map { OvertimeBookingInputs.managerSite($0) },
            jobs: jobs
        )
        let operatives: [[String: Any]] = operativeStore.allOperatives.map { ["id": $0.documentId, "email": $0.email] as [String: Any] }
        // RULEBOOK 1.47.0 §8: each sheet's `bookingsChange` (Not started / Submitted follow it) when the loaded bookings
        // hold that sheet's pay run (`SignedTimesheetChangeContext` answers nil otherwise).
        // Guardrail 1 (review of #234 item 3): a sheet filed under a former, same-email or other-case id is that
        // person's (`personIdSet` through `RulebookPeople.ownerIds`), never only an exact users id match.
        let users = userStore.organizationUsers
        var personById: [String: AppUser] = [:]
        for user in users { personById[user.id.lowercased()] = user }
        for user in users {
            for id in RulebookPeople.ownerIds(for: user, users: users) where personById[id.lowercased()] == nil {
                personById[id.lowercased()] = user
            }
        }
        var withChanges = inputs
        withChanges.sheets = inputs.sheets.enumerated().map { index, sheet in
            guard index < sheetDrafts.count, let draft = sheetDrafts[index],
                  let userId = sheet["userId"] as? String,
                  let user = personById[userId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()],
                  let startKey = sheet["startDayKey"] as? String,
                  let start = OrganizationRulebookContext.date(fromDayKey: startKey) else { return sheet }
            let endKey = sheet["endDayKey"] as? String ?? ""
            let settings = firebaseBackend.currentOrganization?.settings.invoicing ?? .default
            let period = TimesheetPayrollPolicy.periodMatchingStoredStart(
                start,
                storedEnd: endKey.isEmpty ? nil : OrganizationRulebookContext.date(fromDayKey: endKey),
                settings: settings
            )
            guard let change = SignedTimesheetChangeContext.shared.change(draft: draft, user: user, period: period) else { return sheet }
            var out = sheet
            // RULEBOOK 1.55.0 (J4): `changed` and `exported` too — an exported sheet whose bookings changed has a
            // revision due ("Revision due" in the cell).
            // RULEBOOK 1.57.0: `snapshotGapOnly` and `lateExtrasWaiting` too — `payrunSnapshotRows` keeps a gap-only
            // sheet's signed state (`signedTimesheetChangeForReports`), as web `payrunSnapshotData`.
            out["bookingsChange"] = change.reportArgument
            return out
        }
        rows = CanonicalBusinessEngine.payrunSnapshotRows(
            roster: PayrunSnapshotPeople.roster(userStore.organizationUsers),
            organization: organization,
            period: current,
            inputs: withChanges,
            bookings: bookings,
            operatives: operatives,
            // RULEBOOK 1.116.0 §7: the destinations' own lists decide which cells link (`overtimeUserSubjects` inside
            // the script, `userTimesheetSubjects` here) — a cell whose page would not show that person is plain text.
            viewer: userStore.displayUser.map { PayrunSnapshotPeople.person($0) },
            timesheetSubjectIds: userStore.displayUser.flatMap {
                UserTimesheetAccessRulebook.subjectUserIds(viewer: $0, members: userStore.organizationUsers)
            } ?? []
        )
        unreadNotes = unreadSheetNotes(rows)
        // Web #342 `reportGatePeople`: only the people who get a row are waited for.
        let rowPeople = rows.compactMap { personById[$0.personId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] }
        payGate = PrivatePayOverlayReadiness.reportGate(people: rowPeople)
    }

    /// The sentence for each row whose person has a sheet that could not be read (nearly always none).
    private func unreadSheetNotes(_ rows: [PayrunSnapshotRow]) -> [String: String] {
        guard !unreadPersonIds.isEmpty else { return [:] }
        let roster = PayrunSnapshotPeople.roster(userStore.organizationUsers)
        var notes: [String: String] = [:]
        for row in rows {
            notes[row.personId] = CanonicalBusinessEngine.payrunSnapshotUnreadNote(
                personId: row.personId, roster: roster, unreadPersonIds: unreadPersonIds
            )
        }
        return notes
    }

    // MARK: Where a cell opens

    @ViewBuilder
    private func destination(_ link: PayrunSnapshotLink) -> some View {
        let range = OvertimeDayRange(start: link.start, end: link.end)
        Group {
            // RULEBOOK 1.116.0 §7: the viewer's own row (`scope` "mine") opens their own pages.
            let scope: OvertimeScope = link.opensOwnPage ? .mine : .review
            switch link.kind {
            case "timesheet":
                let settings = firebaseBackend.currentOrganization?.settings.invoicing ?? .default
                if link.opensOwnPage, let viewer = userStore.displayUser, let run = week(for: link, settings: settings) {
                    // The stored sheet first, under every id of theirs, as for a notification: never a blank one beside it.
                    LinkedTimesheetReviewView(
                        operative: viewer, settings: settings, firstDay: run.start, namedRun: run, opensOwnPage: true
                    ) { _ in }
                } else if link.opensOwnPage {
                    MyTimesheetView(settings: settings, week: week(for: link, settings: settings))
                } else {
                    OperativeTimesheetsView(settings: settings, week: week(for: link, settings: settings), initialReviewUserId: link.personId)
                }
            case "overtime":
                OvertimeLinesView(subjectId: link.personId, scope: scope, range: range)
            case "expenses":
                PayeClaimsRangeView(kind: .expense, subjectId: link.personId, scope: scope, range: range)
            default:
                PayeClaimsRangeView(kind: .priceWork, subjectId: link.personId, scope: scope, range: range)
            }
        }
        .environmentObject(firebaseBackend)
        .environmentObject(userStore)
        .environmentObject(bookingStore)
        .environmentObject(operativeStore)
        .environmentObject(projectStore)
        .environmentObject(managerScheduleStore)
        .environmentObject(notificationService)
    }

    /// The pay run a timesheet link names, as the timesheet screens read a stored period.
    private func week(for link: PayrunSnapshotLink, settings: OrganizationInvoicingSettings) -> WeekRange? {
        guard let start = OrganizationRulebookContext.date(fromDayKey: link.start) else { return nil }
        return TimesheetPayrollPolicy.periodMatchingStoredStart(
            start,
            storedEnd: OrganizationRulebookContext.date(fromDayKey: link.end),
            settings: settings
        )
    }
}

/// One person: name, user level and employment type, then the four cells. Look only: the label and tone of each cell
/// are the rulebook's; a cell with a link opens it.
struct PayrunSnapshotRowCard: View {
    let row: PayrunSnapshotRow
    /// `PAYRUN_SNAPSHOT_COLUMNS` (Name, User level, Employment type, Timesheet, Overtime, Expenses, Price work).
    let columns: [String]
    /// `PAYRUN_SNAPSHOT_SHEET_UNREAD_NOTE` when one of their sheets could not be read.
    var unreadNote: String? = nil
    let onOpen: (PayrunSnapshotLink) -> Void

    private func title(_ index: Int, fallback: String) -> String {
        index < columns.count ? columns[index] : fallback
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                PPIconTile(symbol: "person.fill", family: .plan, size: 38)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(row.name)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.primary)
                        if !row.active {
                            Text("not active")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text("\(row.levelLabel) · \(row.employmentLabel)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if !row.employmentNote.isEmpty {
                        Text(row.employmentNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let unreadNote {
                        Text(unreadNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                cell(title(3, fallback: "Timesheet"), row.cells.timesheet, id: "timesheet")
                cell(title(4, fallback: "Overtime"), row.cells.overtime, id: "overtime")
                cell(title(5, fallback: "Expenses"), row.cells.expenses, id: "expenses")
                cell(title(6, fallback: "Price work"), row.cells.priceWork, id: "priceWork")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        .accessibilityIdentifier("payrunSnapshot.row.\(row.personId)")
    }

    private func cell(_ title: String, _ cell: PayrunSnapshotCell, id: String) -> some View {
        let style = PayrunSnapshotCellStyle(tone: cell.tone)
        let content = VStack(alignment: .leading, spacing: 3) {
            Text(title.uppercased())
                .font(.caption2.weight(.semibold))
                .tracking(0.6)
                .foregroundStyle(style.caption)
            HStack(spacing: 4) {
                Text(cell.label)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(style.text)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if cell.link != nil {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(style.caption)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, minHeight: 58, alignment: .topLeading)
        .background(style.fill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        return Group {
            if let link = cell.link {
                Button { onOpen(link) } label: { content }
                    .buttonStyle(.plain)
            } else {
                content
            }
        }
        .accessibilityIdentifier("payrunSnapshot.cell.\(id)")
    }
}

/// The colours of a cell tone (look only): `good` green, `warn` amber, `blocked` solid red, `neutral` plain.
struct PayrunSnapshotCellStyle {
    let fill: Color
    let text: Color
    let caption: Color

    init(tone: String) {
        switch tone {
        case "good":
            fill = Color.green.opacity(0.14)
            text = Color.green
            caption = Color.green.opacity(0.8)
        case "warn":
            fill = Color.orange.opacity(0.16)
            text = Color.orange
            caption = Color.orange.opacity(0.85)
        case "blocked":
            fill = PPColor.danger
            text = .white
            caption = Color.white.opacity(0.8)
        default:
            fill = PPColor.well
            text = .primary
            caption = .secondary
        }
    }
}

/// The Payrun Snapshot period choice: one full-width row per period (title, its dates or why it is unavailable, a tick
/// on the chosen one), in the app's grouped-card style. Text stays at full contrast in light and dark mode; an
/// unavailable row says why rather than only greying out. Display only.
struct PayrunSnapshotPeriodChooser: View {
    struct Option: Identifiable, Hashable {
        let id: String
        let title: String
        let detail: String?
        let isEnabled: Bool
        let accessibilityIdentifier: String
    }

    let options: [Option]
    let selection: String
    let onSelect: (String) -> Void

    var body: some View {
        PPGroupedCard {
            ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                if index > 0 { PPRowDivider() }
                row(option)
            }
        }
    }

    private func row(_ option: Option) -> some View {
        let selected = option.id == selection
        return Button {
            // Not `.disabled`: that dims the row's text below AA; an unavailable row says why and ignores the tap.
            guard option.isEnabled else { return }
            onSelect(option.id)
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? PPColor.brand : Color.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(option.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let detail = option.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.footnote)
                            .foregroundStyle(Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if !option.isEnabled {
                    Text("Not available")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier(option.accessibilityIdentifier)
    }
}
