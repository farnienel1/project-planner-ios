//
//  DLScreens.swift
//  Project Planner — Deadlines
//
//  REFERENCE LAYOUTS. Five screens, fully runnable against DLStore's sample
//  data so every #Preview at the bottom renders before you wire anything up.
//  Port each `body` into your own view and bind to your real source.
//
//  Requires: HSTheme.swift, HSComponents.swift, DLModels.swift, DLComponents.swift
//
//  Every screen works identically for a Project and a Small Work. The only
//  difference is the `contextKind` / `contextName` strings passed in.
//

import SwiftUI
import UniformTypeIdentifiers
import Combine

enum DLViewMode: Hashable { case list, timeline }

// =====================================================================
// MARK: - 1. DEADLINES TAB (the main screen)
// =====================================================================

struct DLDeadlinesScreen: View {

    @ObservedObject var store: DLStore

    var contextName: String = "BPR"
    var contextRef: String  = "C746"
    var contextKind: String = "Project"      // or "Small Work"
    var canManage: Bool = true
    var authorName: String = "Unknown"
    var people: [DLPerson] = []
    var siteAudits: [DLSiteAuditRef] = []
    var tradeOptions: [String] = ["General", "Electrical", "Mechanical", "Plumbing & Gas",
                                  "Groundworks", "Scaffolding", "Brick & Block", "Joinery",
                                  "Drylining", "Painting", "Roofing", "Demolition",
                                  "Steel Fixing", "Plant"]
    /// The deadline to save, the copy the Edit form was opened on (nil for a new one) and a picked file.
    /// Saves what the form sends; the answer is why it was not saved, nil once it is.
    var onCommit: ((DLDeadline, DLDeadline?, URL?) async -> String?)? = nil
    var onBack: (() -> Void)? = nil
    var project: Project? = nil
    var jobSiteAudits: [SiteAudit] = []

    @State private var mode: DLViewMode = .list
    @State private var openItem: DLDeadline? = nil
    @State private var showingAdd = false
    @State private var showingFilter = false
    /// The Completed section's Hide / Show (owner 24 Dec): it opens shown.
    @State private var showsCompleted = true

    /// Project name and code, the subtitle of every deadline sheet (FIXES I6).
    private var contextTitle: String { [contextName, contextRef].filter { !$0.isEmpty }.joined(separator: " · ") }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                navBar

                DLNavyContextHeader(
                    contextName: contextName,
                    contextRef: contextRef,
                    contextKind: contextKind,
                    summary: store.summaryLine
                )
            }
            .padding(.bottom, PPMetrics.headerBottomPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .ppNavyHeader()

            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    segments

                    if mode == .list {
                        listBody
                    } else {
                        timelineBody
                    }

                    Color.clear.frame(height: 26)
                }
                .padding(.top, 4)
            }
            .modifier(DLDeadlinesContentSheet())
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationBarHidden(true)
        .sheet(item: $openItem) { item in
            DLDeadlineDetailSheet(
                item: item,
                store: store,
                contextTitle: contextTitle,
                canManage: canManage,
                authorName: authorName,
                siteAudits: siteAudits,
                project: project,
                jobSiteAudits: jobSiteAudits,
                people: people,
                tradeOptions: tradeOptions,
                contextKind: contextKind,
                onCommit: onCommit
            )
        }
        .sheet(isPresented: $showingFilter) {
            DLFilterSheet(store: store)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showingAdd) {
            DLEditDeadlineScreen(
                contextKind: contextKind,
                contextTitle: contextTitle,
                people: people,
                siteAudits: siteAudits,
                tradeOptions: tradeOptions,
                authorName: authorName,
                onSave: { deadline, fileURL in
                    if let onCommit { return await onCommit(deadline, nil, fileURL) }
                    store.upsert(deadline)
                    return nil
                }
            )
        }
        .bookingNotSavedAlert($store.notSaved, screenCovered: openItem != nil || showingAdd || showingFilter, title: "Deadlines")
    }

    // MARK: Nav

    private var navBar: some View {
        HSNavBar(title: "Deadlines",
                 subtitle: "\(contextName) · \(contextRef)",
                 onBack: onBack) {
            HStack(spacing: 8) {
                Button {
                    HSHaptic.select()
                    mode = (mode == .list) ? .timeline : .list
                } label: {
                    Image(systemName: mode == .list ? "chart.bar.doc.horizontal" : "list.bullet")
                }
                    .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
                    .accessibilityLabel(mode == .list ? "Show timeline" : "Show list")
                    .accessibilityIdentifier("dlDeadlinesScreen.chartBarDocHorizontal")
                if canManage {
                    Button {
                        HSHaptic.tap(); showingAdd = true
                    } label: {
                        Image(systemName: "plus")
                    }
                        .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
                        .accessibilityLabel("Add deadline")
                        .accessibilityIdentifier("dlDeadlinesScreen.add")
                }
            }
        }
    }

    // MARK: Segments + filters

    /// The tabs (RULEBOOK 1.94.0 §23 `DEADLINE_TABS`) with their `deadlineTabCounts`.
    private var segments: some View {
        let counts = store.tabCounts
        return VStack(spacing: 10) {
            HSSegmented(items: DLFilter.allCases.map { tab in
                HSSegmented<DLFilter>.Item(id: tab, title: tab.label, count: counts[tab.rawValue] ?? 0)
            }, selection: $store.filter, tint: PPColor.brand)

            HStack(spacing: 8) {
                HSSearchField(placeholder: "Search deadlines, floors, trades", text: $store.search)
                DLFilterButton(activeCount: store.activeFilterCount) { showingFilter = true }
                DLGroupingButton(grouping: $store.grouping)
            }
            .hsGutter()
        }
        .padding(.top, HSMetric.sectionGapTop)
    }

    // MARK: List

    @ViewBuilder
    private var listBody: some View {
        let groups = store.groups()

        if groups.isEmpty {
            if store.isNarrowed && !store.scopedItems.isEmpty {
                HSEmptyState(icon: "line.3.horizontal.decrease",
                             title: "No deadlines match these filters",
                             message: "Change or clear the filters to see more.",
                             actionTitle: "Clear filters",
                             action: { HSHaptic.select(); store.clearFilters() })
                .hsGutter()
                .padding(.top, 30)
            } else {
                HSEmptyState(icon: "calendar.badge.checkmark",
                             title: emptyTitle,
                             message: emptyMessage,
                             actionTitle: canManage && store.filter == .all ? CanonicalBusinessEngine.deadlineAddLabel() : nil,
                             action: canManage && store.filter == .all ? { HSHaptic.tap(); showingAdd = true } : nil)
                .hsGutter()
                .padding(.top, 30)
            }
        } else {
            // FIXES I1: a plain VStack, and each card keyed by its group and what it shows. A lazy stack kept the
            // card it had drawn when a deadline moved group (Mark complete, Reschedule), so the list showed the old
            // card while the header already counted the change.
            VStack(spacing: 0) {
                ForEach(groups) { group in
                    DLGroupHeader(title: group.title, count: group.items.count, accent: group.accent,
                                  isShown: group.canCollapse ? showsCompleted : nil,
                                  onToggle: { showsCompleted.toggle() })
                        .hsGutter()
                        .padding(.top, HSMetric.sectionGapTop)
                        .padding(.bottom, HSMetric.sectionGapBot)

                    ForEach(group.canCollapse && !showsCompleted ? [] : group.items) { item in
                        DLDeadlineCard(item: item,
                                       showLocation: store.grouping != .location,
                                       onOpen: { openItem = item },
                                       onUpdate: canManage ? { openItem = item } : nil)
                            .id("\(group.id)|\(item.id)|\(item.status.rawValue)|\(item.due?.timeIntervalSince1970 ?? 0)|\(item.progress)")
                            .hsGutter()
                            .padding(.bottom, HSMetric.rowGap)
                    }
                }
            }
        }
    }

    private var emptyTitle: String {
        switch store.filter {
        case .overdue:    return "Nothing overdue"
        case .behindPace: return "Everything on pace"
        case .thisWeek:   return "Nothing due this week"
        case .completed:  return "Nothing completed yet"
        case .all:        return "No deadlines yet"
        }
    }

    private var emptyMessage: String {
        store.filter == .all
            ? (canManage
               ? "Add the key dates for this \(contextKind.lowercased()) — first fix, sign-offs, handovers — and they will show here in order of urgency."
               : "Deadlines assigned to you on this \(contextKind.lowercased()) will show here.")
            : "Nothing matches this filter right now. Switch back to All to see the full programme."
    }

    // MARK: Timeline

    @ViewBuilder
    private var timelineBody: some View {
        let timeline = store.timeline()

        VStack(alignment: .leading, spacing: 10) {
            HSSectionHeader(title: "Six week view")
                .hsGutter()

            if let timeline, !timeline.rows.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    DLTimelineScale(windowStart: timeline.start, windowDays: timeline.days)
                        .padding(.horizontal, 12)
                        .padding(.top, 12)
                        .padding(.bottom, 4)

                    ForEach(Array(timeline.rows.enumerated()), id: \.element.id) { idx, row in
                        DLTimelineRow(row: row,
                                      windowDays: timeline.days,
                                      onOpen: { openItem = row.item })
                        if idx < timeline.rows.count - 1 { HSDivider(inset: 12) }
                    }
                }
                .background(HS.card)
                .clipShape(RoundedRectangle(cornerRadius: HSMetric.cardRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: HSMetric.cardRadius, style: .continuous)
                        .strokeBorder(HS.line, lineWidth: 1)
                )
                .overlay(alignment: .topLeading) {
                    // "Today" line drawn across every row.
                    GeometryReader { geo in
                        let usable = geo.size.width - 24
                        let x = 12 + usable * CGFloat(timeline.todayFrom / Double(timeline.days))
                        Rectangle()
                            .fill(HS.teal.opacity(0.55))
                            .frame(width: 1.5)
                            .offset(x: x, y: 26)
                    }
                }
                .shadow(color: HS.shadowStrong, radius: 14, x: 0, y: 6)
                .hsGutter()

                Text("Bars run start to due. The pale end of a bar is work still outstanding; the teal line is today.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(HS.slate2)
                    .hsNoClip(3)
                    .hsGutter()
                    .padding(.top, 8)
            } else {
                HSEmptyState(icon: "chart.bar.doc.horizontal",
                             title: "Nothing to plot",
                             message: "Deadlines with a start and due date appear here as bars.")
                    .hsGutter()
                    .padding(.top, 20)
            }
        }
        .padding(.top, HSMetric.sectionGapTop)
    }
}

// =====================================================================
// MARK: - 2. DEADLINE DETAIL SHEET
// =====================================================================

struct DLDeadlineDetailSheet: View {

    let item: DLDeadline
    @ObservedObject var store: DLStore
    /// Project name and code for the subtitle (FIXES I6: never the floor).
    var contextTitle: String = ""
    var canManage: Bool = true
    var authorName: String = "Unknown"
    var siteAudits: [DLSiteAuditRef] = []
    var project: Project? = nil
    var jobSiteAudits: [SiteAudit] = []
    var people: [DLPerson] = []
    var tradeOptions: [String] = ["General"]
    var contextKind: String = "Project"
    /// The deadline to save, the copy the Edit form was opened on (nil for a new one) and a picked file.
    /// Saves what the form sends; the answer is why it was not saved, nil once it is.
    var onCommit: ((DLDeadline, DLDeadline?, URL?) async -> String?)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var showReschedule = false
    /// The copy the Edit form was opened on; it stays that copy when the list refreshes behind the form, so saving can
    /// tell that somebody else changed the deadline meanwhile.
    @State private var editing: DLDeadline?
    @State private var percent: Int = 0
    @State private var confirmComplete = false
    @State private var preview: HSDocumentPreviewItem?
    @State private var openAudit: SiteAudit?
    @State private var reportTarget: FileReportTarget?

    private var live: DLDeadline { store.items.first(where: { $0.id == item.id }) ?? item }
    /// RULEBOOK 1.94.0 §23 `deadlineDisplay` of the live copy.
    private var liveView: RulebookDeadlineDisplay { live.display() }

    var body: some View {
        VStack(spacing: 0) {
            HSNavBar(title: "Deadline",
                     subtitle: contextTitle.isEmpty ? nil : contextTitle,
                     onBack: { dismiss() },
                     backSymbol: "xmark") {
                if canManage {
                    Button {
                        HSHaptic.tap()
                        editing = live
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
                    .accessibilityIdentifier("dlDeadlineDetail.editDeadline")
                    .accessibilityLabel("Edit deadline")
                }
            }
            .modifier(DLNavyBand())

            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    DLDetailHero(item: live)
                        .hsGutter()
                        .padding(.top, 4)

                    progressCard
                    detailsCard
                    attachmentCard
                    dependenciesSection
                    notesCard
                    historySection

                    Color.clear.frame(height: 20)
                }
            }
            .modifier(DLDeadlinesContentSheet())

            // Owner 25 Nov: Reschedule stays on a completed deadline, as on web; Mark complete is replaced by
            // Reopen (RULEBOOK 1.95.0 `deadlineReopenFields`), after which Mark complete and Save progress show again.
            if canManage {
                HSBottomBar {
                    HStack(spacing: 10) {
                        Button {
                            HSHaptic.tap(); showReschedule = true
                        } label: {
                            Label("Reschedule", systemImage: "calendar.badge.clock")
                        }
                        .accessibilityIdentifier("dlDeadlineDetail.reschedule")
                        .buttonStyle(HSGhostButton(tint: HS.amber))

                        if live.status != .complete {
                            Button {
                                // The save haptic plays when the host's save finishes (ProjectDeadlinesView).
                                store.complete(live, author: authorName)
                                confirmComplete = true
                            } label: {
                                Label("Mark complete", systemImage: "checkmark")
                            }
                            .accessibilityIdentifier("dlDeadlineDetail.markComplete")
                            .buttonStyle(HSFilledButton(tone: .blue))
                        } else {
                            Button {
                                HSHaptic.tap()
                                if !store.reopen(live, author: authorName) { Feedback.saved(false) }
                            } label: {
                                Label(CanonicalBusinessEngine.deadlineReopenLabel(), systemImage: "arrow.uturn.backward")
                            }
                            .accessibilityIdentifier("dlDeadlineDetail.reopen")
                            .buttonStyle(HSFilledButton(tone: .blue))
                        }
                    }
                }
            }
        }
        .background(PPColor.page.ignoresSafeArea())
        .onAppear { percent = live.progressPercent }
        .onChange(of: live.progressPercent) { _, newValue in percent = newValue }
        .sheet(isPresented: $showReschedule) {
            DLRescheduleSheet(item: live, store: store, authorName: authorName)
        }
        .sheet(item: $editing, onDismiss: { store.unanswered = [:] }) { opened in
            DLEditDeadlineScreen(
                contextKind: contextKind,
                contextTitle: contextTitle,
                existing: opened,
                people: people,
                siteAudits: siteAudits,
                tradeOptions: tradeOptions,
                authorName: authorName,
                onSave: { deadline, fileURL in
                    if let onCommit { return await onCommit(deadline, opened, fileURL) }
                    store.upsert(deadline, opened: opened)
                    return nil
                }
            )
        }
        .sheet(item: $preview) { item in
            InAppRemoteDocumentViewer(source: item.source, title: item.title, noun: item.noun)
        }
        .sheet(item: $openAudit) { audit in
            SiteAuditDetailView(audit: audit, project: project)
        }
        .fileReportSheet($reportTarget)
        .bookingNotSavedAlert($store.notSaved, screenCovered: isCovered, title: "Deadlines")
    }

    private var isCovered: Bool {
        editing != nil || showReschedule || preview != nil || openAudit != nil || reportTarget != nil
    }

    // MARK: Progress

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("PROGRESS")
                    .font(HSFont.sectionLabel).tracking(0.9)
                    .foregroundStyle(HS.slate2)
                Spacer()
                HSBadge(text: live.status.label,
                        tone: badgeTone(for: live.status),
                        icon: live.status.icon)
            }

            DLPacingBlock(item: live)

            // FIXES I3: a completed deadline shows 100% and no Save progress.
            if canManage && live.status != .complete {
                DLProgressPicker(percent: $percent)

                if percent != live.progressPercent {
                    Button {
                        store.setProgress(live, to: percent, author: authorName)
                    } label: {
                        Text("Save progress")
                    }
                    .accessibilityIdentifier("dlDeadlineDetail.saveProgress")
                    .buttonStyle(HSFilledButton(tone: .blue, size: 12))
                }
            }

            if let pace = liveView.paceText {
                Text("\(liveView.statusLabel): \(pace) by today.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(HS.inkSoft)
                    .hsNoClip(4)
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(HS.amberBg)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
        }
        .hsCard()
        .hsGutter()
        .padding(.top, HSMetric.sectionGapTop)
    }

    private func badgeTone(for status: DLStatus) -> HSBadge.Tone {
        switch status {
        case .complete:   return .ok
        case .blocked:    return .scheduled
        case .inProgress: return .brand
        case .notStarted: return .neutral
        }
    }

    // MARK: Details

    private var detailsCard: some View {
        VStack(spacing: 0) {
            HSRowGroup {
                DLFieldRow(icon: "building.2.fill", tint: HS.inkSoft, label: "Location") {
                    Text(live.floorsText ?? "Not set")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(HS.ink).hsNoClip(2)
                }
                HSDivider(inset: 62)
                DLFieldRow(icon: "wrench.and.screwdriver.fill", tint: HS.blue, label: "Trade") {
                    Text(live.trade ?? "Not set")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(HS.ink).hsNoClip(2)
                }
                HSDivider(inset: 62)
                DLFieldRow(icon: "person.2.fill", tint: HS.violet, label: "Responsible") {
                    Text(live.assignees.isEmpty
                         ? "Unassigned"
                         : live.assignees.joined(separator: ", ")
                            + (live.company.map { " · \($0)" } ?? ""))
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(HS.ink).hsNoClip(3)
                }
                HSDivider(inset: 62)
                DLFieldRow(icon: "bell.fill", tint: HS.amber, label: "Reminder") {
                    Text(live.reminderDaysBefore.map { "\($0) days before, and on the day" } ?? "None")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(HS.ink).hsNoClip(2)
                }
            }
            .hsGutter()
        }
        .padding(.top, HSMetric.rowGap)
    }

    @ViewBuilder
    private var attachmentCard: some View {
        let hasFile = (live.fileURL?.isEmpty == false) || (live.fileName?.isEmpty == false)
        let audit = siteAudits.first(where: { $0.id == live.siteAuditId })
        if hasFile || live.siteAuditId != nil {
            VStack(alignment: .leading, spacing: HSMetric.sectionGapBot) {
                HSSectionHeader(title: "Attached").hsGutter()
                HSRowGroup {
                    if hasFile {
                        Button {
                            HSHaptic.tap()
                            if let raw = live.fileURL, let url = URL(string: raw) {
                                preview = HSDocumentPreviewItem(title: live.fileName ?? live.title, remoteURL: url, noun: "file")
                            }
                        } label: {
                            DLFieldRow(icon: "doc.fill", tint: HS.blue, label: "File") {
                                Text(live.fileName ?? "Attached file")
                                    .font(.system(size: 14.5, weight: .semibold))
                                    .foregroundStyle(HS.ink).hsNoClip(2)
                            }
                        }
                        .accessibilityIdentifier("dlDeadlineDetail.file")
                        .buttonStyle(HSPressStyle())
                        .fileReportContextMenu(
                            FileReportTarget(
                                surface: "deadline",
                                parentId: live.id.uuidString,
                                fileRef: live.fileURL ?? "",
                                fileName: live.fileName ?? ""
                            ),
                            presented: $reportTarget
                        )
                    }
                    if hasFile && live.siteAuditId != nil {
                        HSDivider(inset: 62)
                    }
                    if live.siteAuditId != nil {
                        Button {
                            HSHaptic.tap()
                            if let audit = jobSiteAudits.first(where: { $0.id == live.siteAuditId }) {
                                openAudit = audit
                            }
                        } label: {
                            DLFieldRow(icon: "clipboard.fill", tint: PPColor.brand, label: "Site audit") {
                                HStack(spacing: 6) {
                                    Text(audit?.title ?? live.siteAuditTitle ?? "Attached site audit")
                                        .font(.system(size: 14.5, weight: .semibold))
                                        .foregroundStyle(HS.ink)
                                        .hsNoClip(2)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(HS.slate2)
                                }
                            }
                        }
                        .accessibilityIdentifier("dlDeadlineDetail.clipboardFill")
                        .buttonStyle(HSPressStyle())
                        .disabled(jobSiteAudits.first(where: { $0.id == live.siteAuditId }) == nil)
                    }
                }
                .hsGutter()
            }
            .padding(.top, HSMetric.sectionGapTop)
        }
    }

    // MARK: Dependencies

    @ViewBuilder
    private var dependenciesSection: some View {
        let before = store.predecessors(of: live)
        let after  = store.dependents(of: live)

        if !before.isEmpty || !after.isEmpty {
            VStack(alignment: .leading, spacing: HSMetric.sectionGapBot) {
                HSSectionHeader(title: "Knock-on effects").hsGutter()

                HSRowGroup {
                    ForEach(Array(before.enumerated()), id: \.element.id) { idx, dep in
                        DLDependencyRow(item: dep, direction: .predecessor, onOpen: {})
                        if idx < before.count - 1 || !after.isEmpty { HSDivider(inset: 62) }
                    }
                    ForEach(Array(after.enumerated()), id: \.element.id) { idx, dep in
                        DLDependencyRow(item: dep, direction: .dependent, onOpen: {})
                        if idx < after.count - 1 { HSDivider(inset: 62) }
                    }
                }
                .hsGutter()
            }
            .padding(.top, HSMetric.sectionGapTop)
        }
    }

    // MARK: Notes

    @ViewBuilder
    private var notesCard: some View {
        if let detail = live.detail, !detail.isEmpty {
            VStack(alignment: .leading, spacing: HSMetric.sectionGapBot) {
                HSSectionHeader(title: "Scope").hsGutter()
                Text(detail)
                    .font(HSFont.body)
                    .foregroundStyle(HS.inkSoft)
                    .hsNoClip(8)
                    .hsCard()
                    .hsGutter()
            }
            .padding(.top, HSMetric.sectionGapTop)
        }
    }

    // MARK: History

    @ViewBuilder
    private var historySection: some View {
        if !live.history.isEmpty {
            VStack(alignment: .leading, spacing: HSMetric.sectionGapBot) {
                HSSectionHeader(title: "History").hsGutter()

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(live.history.enumerated()), id: \.element.id) { idx, change in
                        DLHistoryRow(change: change, isLast: idx == live.history.count - 1)
                    }
                }
                .hsCard()
                .hsGutter()

                Text("Every date change is recorded with who moved it and why. This is the record you will want if the programme is ever disputed.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(HS.slate2)
                    .hsNoClip(3)
                    .hsGutter()
                    .padding(.top, 6)
            }
            .padding(.top, HSMetric.sectionGapTop)
        }
    }
}

// =====================================================================
// MARK: - 3. RESCHEDULE SHEET
// =====================================================================
//
// A date cannot be moved without a reason. That single constraint is what
// turns the deadline list into an audit trail instead of a wishlist.

struct DLRescheduleSheet: View {

    let item: DLDeadline
    @ObservedObject var store: DLStore
    var authorName: String = "Unknown"

    @Environment(\.dismiss) private var dismiss
    @State private var newDate: Date
    @State private var reason: String = ""
    @State private var picked: String? = nil

    /// RULEBOOK 1.95.0 `DEADLINE_RESCHEDULE_REASONS` (ends with "Other"). The fallback is shown only when the script
    /// did not load; the save still asks the rulebook.
    private let reasons: [String] = CanonicalBusinessEngine.deadlineRescheduleReasons()
        ?? ["Materials", "Preceding trade", "Access", "Weather", "Labour",
            "Client change", "Design change", "Inspection", "Other"]

    init(item: DLDeadline, store: DLStore, authorName: String = "Unknown") {
        self.item = item
        _store = ObservedObject(wrappedValue: store)
        self.authorName = authorName
        _newDate = State(initialValue: item.due ?? Date())
    }

    /// Whole organisation days moved (sign only: later or earlier). The words are `deadlineMovedNote`. With no due date
    /// yet it counts from today, the day the calendar opens on.
    private var movedDays: Int {
        let cal = OrganizationRulebookContext.calendar
        return cal.dateComponents([.day], from: cal.startOfDay(for: item.due ?? Date()), to: cal.startOfDay(for: newDate)).day ?? 0
    }

    /// RULEBOOK 1.95.0 `deadlineRescheduleReasonError`: a reason is required, and "Other" needs a note.
    private var reasonError: String? {
        CanonicalBusinessEngine.deadlineRescheduleReasonError(reason: picked, note: reason)
    }

    private var isOther: Bool { picked == "Other" }

    private var canSave: Bool { movedDays != 0 && reasonError == nil }

    var body: some View {
        VStack(spacing: 0) {
            HSNavBar(title: "Reschedule",
                     subtitle: item.title,
                     onBack: { dismiss() },
                     backSymbol: "xmark") { EmptyView() }
                .modifier(DLNavyBand())

            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {

                    // Current → new
                    HStack(spacing: 14) {
                        dateBlock(label: "CURRENTLY", date: item.due, tint: HS.slate)
                        Image(systemName: "arrow.right")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(HS.slate2)
                        dateBlock(label: "MOVING TO", date: newDate,
                                  tint: item.due == nil || movedDays == 0 ? HS.slate : (movedDays > 0 ? HS.red : HS.green))
                    }
                    .hsCard()
                    .hsGutter()
                    .padding(.top, 8)

                    if movedDays != 0, let due = item.due {
                        Text(CanonicalBusinessEngine.deadlineMovedNote(from: due, to: newDate) ?? "")
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundStyle(movedDays > 0 ? HS.red : HS.green)
                            .hsGutter()
                            .padding(.top, 8)
                    }

                    DatePicker("", selection: $newDate, displayedComponents: .date)
                        .environment(\.calendar, OrganizationRulebookContext.calendar)
                        .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                        .accessibilityIdentifier("dlReschedule.datePicker")
                        .datePickerStyle(.graphical)
                        .tint(PPColor.brand)
                        .hsCard()
                        .hsGutter()
                        .padding(.top, HSMetric.rowGap)

                    impactWarning

                    // Reason
                    VStack(alignment: .leading, spacing: HSMetric.sectionGapBot) {
                        HSSectionHeader(title: "Reason — required").hsGutter()

                        // FIXES I8: the reasons wrap, so every one is visible.
                        PPWrapLayout(spacing: 8) {
                                ForEach(reasons, id: \.self) { r in
                                    let active = picked == r
                                    Button {
                                        HSHaptic.select()
                                        picked = active ? nil : r
                                    } label: {
                                        Text(r)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(active ? HS.onAccent : HS.inkSoft)
                                            .lineLimit(1)
                                            .fixedSize()
                                            .padding(.horizontal, 13)
                                            .padding(.vertical, 8)
                                            .background(active ? PPColor.brand : HS.fill)
                                            .clipShape(Capsule())
                                    }
                                    .accessibilityIdentifier("dlReschedule.row.\(r).\(AccessibilityID.token(r))")
                                    .buttonStyle(HSPressStyle())
                                }
                        }
                        .hsGutter()

                        TextField(isOther ? "Add a note (required)" : "Add detail (optional)", text: $reason, axis: .vertical)
                            .accessibilityIdentifier("dlReschedule.addDetailOptional")
                            .font(HSFont.body)
                            .foregroundStyle(HS.ink)
                            .lineLimit(2...5)
                            .hsCard()
                            .hsGutter()
                    }
                    .padding(.top, HSMetric.sectionGapTop)

                    Color.clear.frame(height: 20)
                }
            }
            .modifier(DLDeadlinesContentSheet())

            HSBottomBar {
                VStack(spacing: 8) {
                    if !canSave {
                        Text(movedDays == 0
                             ? "Pick a different date to continue"
                             : (reasonError ?? "Choose a reason to continue"))
                            .font(.system(size: 12))
                            .foregroundStyle(HS.slate2)
                    }
                    Button {
                        guard let picked, reasonError == nil,
                              let text = CanonicalBusinessEngine.deadlineRescheduleReasonText(reason: picked, note: reason)
                        else { return }
                        store.reschedule(item, to: newDate, reason: text, author: authorName)
                        dismiss()
                    } label: {
                        Text("Confirm new date")
                    }
                    .accessibilityIdentifier("dlReschedule.button")
                    .buttonStyle(HSFilledButton(tone: .blue))
                    .disabled(!canSave)
                    .opacity(canSave ? 1 : 0.45)
                }
            }
        }
        .background(PPColor.page.ignoresSafeArea())
    }

    /// `date` nil: the deadline has no due date yet.
    private func dateBlock(label: String, date: Date?, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10, weight: .bold)).tracking(0.8)
                .foregroundStyle(HS.slate2)
            Text(date.map { DLFormat.day($0) } ?? "No due date")
                .font(.system(size: 19, weight: .heavy))
                .foregroundStyle(tint)
                .lineLimit(1).minimumScaleFactor(0.7)
            Text(date.map { DLFormat.weekCommencing($0) } ?? " ")
                .font(.system(size: 11))
                .foregroundStyle(HS.slate2)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var impactWarning: some View {
        let knockOn = store.dependents(of: item)
        if !knockOn.isEmpty && movedDays > 0 {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(HS.violet)
                    Text("\(knockOn.count) deadline\(knockOn.count == 1 ? "" : "s") depend\(knockOn.count == 1 ? "s" : "") on this")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(HS.ink)
                        .hsNoClip(2)
                }
                ForEach(knockOn) { dep in
                    let dueWords = dep.due.map { "currently due \(DLFormat.day($0))" } ?? "no due date"
                    Text("· \(dep.title) — \(dueWords)")
                        .font(.system(size: 12))
                        .foregroundStyle(HS.inkSoft)
                        .hsNoClip(2)
                }
                Text("They are not moved automatically. Review them after saving.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(HS.slate)
                    .hsNoClip(2)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(HS.violetBg)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .hsGutter()
            .padding(.top, HSMetric.rowGap)
        }
    }
}

// =====================================================================
// MARK: - 4. ADD / EDIT DEADLINE
// =====================================================================

struct DLEditDeadlineScreen: View {

    var contextKind: String = "Project"
    /// Project name and code for the subtitle (FIXES I6); the kind when not given.
    var contextTitle: String = ""
    var existing: DLDeadline? = nil
    var people: [DLPerson] = []
    var siteAudits: [DLSiteAuditRef] = []
    var tradeOptions: [String] = ["General"]
    var authorName: String = "Unknown"
    var createdByUserId: String = ""
    var projectId: UUID? = nil
    var pendingFileURL: URL? = nil
    var pendingFileName: String? = nil
    /// Why it was not saved; nil once it is, and then the form closes.
    var onSave: ((DLDeadline, URL?) async -> String?)? = nil

    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    /// Custom floors typed by the person (comma-separated for several); preset floors are in `presetFloors`.
    @State private var location = ""
    @State private var locationIsCustom = false
    /// RULEBOOK 1.92.0: a deadline may be on several floors — the preset floors picked, in the order picked.
    @State private var presetFloors: [String] = []
    @State private var trade = "General"
    @State private var due = Date()
    /// The person put a due date on a deadline that has none, while this form was open (`dueToSave`).
    @State private var duePicked = false
    @State private var start = Date()
    @State private var hasStart = true
    @State private var selectedPersonIds: Set<String> = []
    @State private var extraSearch = ""
    @State private var isCritical = false
    @State private var reminder = true
    @State private var detail = ""
    @State private var selectedAuditId: UUID?
    @State private var showingAuditPicker = false
    @State private var showingFilePicker = false
    @State private var pickedFileURL: URL?
    @State private var pickedFileName: String?
    @State private var saving = false
    @State private var saveTask: Task<Void, Never>?
    @State private var notSaved: String?
    /// What the last press sent, so a second press is the same deadline and never a second one (`draftToSend`).
    @State private var sent: DLDeadline?

    private let locationPresets = [
        "Ground Floor",
        "1st Floor", "2nd Floor", "3rd Floor", "4th Floor",
        "5th Floor", "6th Floor", "7th Floor", "8th Floor",
        "Roof", "Risers", "External", "Basement",
        // Rulebook 1.94.1: the "Multiple floors" chip lists the deadline under that section (as web).
        "Multiple floors"
    ]

    private var canSave: Bool { !title.trimmingCharacters(in: .whitespaces).isEmpty && datesError == nil }

    /// Why these dates are refused, as on the website: "The due date is before the start date."
    private var datesError: String? {
        guard !title.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return CanonicalBusinessEngine.deadlineFormError(
            existing: existing?.saveDocument,
            title: title,
            startDayKey: hasStart ? OrganizationRulebookContext.dayKey(start) : nil,
            dueDayKey: dueToSave.map { OrganizationRulebookContext.dayKey($0) }
        )
    }

    /// The due date to save: the one in the Due box. Editing a deadline that has none, the box is empty until the person
    /// taps it (`deadlineFormSave` keeps such a deadline with none).
    private var dueToSave: Date? { Self.dueToSave(existing: existing, shown: due, picked: duePicked) }

    static func dueToSave(existing: DLDeadline?, shown: Date, picked: Bool) -> Date? {
        if let existing, existing.due == nil, !picked { return nil }
        return shown
    }

    /// `deadlineFormTrades`: with this deadline's own trade when it is spelled like none of them.
    private var offeredTrades: [String] {
        let offered = CanonicalBusinessEngine.deadlineFormTrades(existing?.trade)
        return offered.isEmpty ? tradeOptions : offered
    }

    /// RULEBOOK 1.190.0 §23: the people offered, after those on this deadline who no longer are (`deadlineFormKept`), so an
    /// edit never drops somebody unseen.
    private var formPeople: [DLPerson] { (existing?.keptOnForm(people: people, audits: siteAudits).people ?? []) + people }
    private var livePeople: [DLPerson] { people.filter(\.isLive) }
    private var extraPeople: [DLPerson] {
        let q = extraSearch.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return formPeople.filter { person in
            guard !person.isLive else { return false }
            if q.isEmpty { return true }
            return person.name.lowercased().contains(q) || person.subtitle.lowercased().contains(q)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HSNavBar(title: existing == nil ? "New deadline" : "Edit deadline",
                     subtitle: contextTitle.isEmpty ? contextKind : contextTitle,
                     // While it is being saved this only closes the form: the save goes on, and the page behind says so when
                     // it is refused (`onSave` answers to a cancelled task).
                     onBack: {
                         saveTask?.cancel()
                         dismiss()
                     },
                     backSymbol: "xmark") { EmptyView() }
                .modifier(DLNavyBand())

            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    whatSection
                    whereSection
                    whenSection
                    whoSection
                    attachSection
                    flagsSection
                    Color.clear.frame(height: 20)
                }
            }
            .modifier(DLDeadlinesContentSheet())

            HSBottomBar {
                VStack(spacing: 8) {
                    if let datesError {
                        Text(datesError)
                            .font(.system(size: 12))
                            .foregroundStyle(HS.red)
                            .accessibilityIdentifier("dlEditDeadlineScreen.datesError")
                    } else if !canSave {
                        Text("Give the deadline a title to continue")
                            .font(.system(size: 12))
                            .foregroundStyle(HS.slate2)
                    }
                    Button {
                        save()
                    } label: {
                        Text(saving ? "Saving…" : existing == nil ? "Add deadline" : "Save changes")
                    }
                    .accessibilityIdentifier("dlEditDeadlineScreen.addDeadline")
                    .buttonStyle(HSFilledButton(tone: .blue))
                    .disabled(!canSave || saving)
                    .opacity(canSave && !saving ? 1 : 0.45)
                }
            }
        }
        .background(PPColor.page.ignoresSafeArea())
        .sheet(isPresented: $showingAuditPicker) {
            DLSiteAuditAttachSheet(
                audits: siteAudits,
                selectedId: $selectedAuditId
            )
        }
        .fileImporter(
            isPresented: $showingFilePicker,
            allowedContentTypes: StorageUploadPolicy.workFileContentTypes,
            allowsMultipleSelection: false
        ) { result in
            if case .success(let urls) = result, let url = urls.first, let persisted = HSImportedFile.persist(url) {
                pickedFileURL = persisted.url
                pickedFileName = persisted.name
            }
        }
        .onAppear { hydrateFromExisting() }
        .interactiveDismissDisabled(saving)
        .alert("Deadlines", isPresented: Binding(
            get: { notSaved != nil },
            set: { if !$0 { notSaved = nil } }
        )) {
            Button("OK", role: .cancel) { notSaved = nil }
                .accessibilityIdentifier("dlEditDeadlineScreen.notSavedOk")
        } message: {
            Text(notSaved ?? "")
        }
    }

    /// Point 33: the form closes once the deadline is saved. Refused, it stays as typed and says why.
    private func save() {
        guard !saving else { return }
        saving = true
        let draft = Self.draftToSend(builtDeadline(), after: sent)
        sent = draft
        saveTask = Task {
            let refusal = await onSave?(draft, pickedFileURL)
            // Closed meanwhile: `dismiss` could close a form opened since.
            guard !Task.isCancelled else { return }
            saving = false
            if let refusal {
                notSaved = refusal
            } else {
                dismiss()
            }
        }
    }

    /// A press after one that was refused sends the same deadline (its id, and the same line in its history for the same
    /// change), so one that was stored after all while its answer was lost is not added twice (`deadlineListSavePlan`).
    static func draftToSend(_ draft: DLDeadline, after sent: DLDeadline?) -> DLDeadline {
        guard let sent else { return draft }
        var next = draft
        next.id = sent.id
        next.history = draft.history.map { line in
            guard !sent.history.contains(line) else { return line }
            return sent.history.first { $0.kind == line.kind && $0.author == line.author && !draft.history.contains($0) } ?? line
        }
        return next
    }

    private var whatSection: some View {
        VStack(alignment: .leading, spacing: HSMetric.sectionGapBot) {
            HSSectionHeader(title: "What is due").hsGutter()
            VStack(alignment: .leading, spacing: 10) {
                TextField("e.g. 3rd Floor WC 1st Fix", text: $title)
                    .accessibilityIdentifier("dlEditDeadlineScreen.eG3rdFloorWC1st")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(HS.ink)
                HSDivider(inset: 0)
                TextField("Scope detail (optional)", text: $detail, axis: .vertical)
                    .accessibilityIdentifier("dlEditDeadlineScreen.scopeDetailOptional")
                    .font(HSFont.body)
                    .foregroundStyle(HS.inkSoft)
                    .lineLimit(2...5)
            }
            .hsCard()
            .hsGutter()
        }
        .padding(.top, 8)
    }

    private var whereSection: some View {
        VStack(alignment: .leading, spacing: HSMetric.sectionGapBot) {
            HSSectionHeader(title: "Where").hsGutter()

            Color.clear
                .frame(height: 38)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .leading) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            locationChip(title: "Custom", selected: locationIsCustom) {
                                HSHaptic.select()
                                locationIsCustom.toggle()
                            }
                            ForEach(locationPresets, id: \.self) { area in
                                locationChip(title: area, selected: presetFloors.contains(area)) {
                                    HSHaptic.select()
                                    if let i = presetFloors.firstIndex(of: area) {
                                        presetFloors.remove(at: i)
                                    } else {
                                        presetFloors.append(area)
                                    }
                                }
                            }
                        }
                        .hsGutter()
                    }
                }

            if locationIsCustom {
                TextField("Type floor or area (comma for several)", text: $location)
                    .accessibilityIdentifier("dlEditDeadlineScreen.typeFloorOrArea")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(HS.ink)
                    .hsCard()
                    .hsGutter()
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.top, HSMetric.sectionGapTop)
        .animation(.easeOut(duration: 0.18), value: locationIsCustom)
    }

    private func locationChip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(selected ? HS.onAccent : HS.slate)
                .fixedSize()
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(selected ? PPColor.brand : HS.fill)
                .clipShape(Capsule())
        }
        .accessibilityIdentifier("dlEditDeadlineScreen.\(AccessibilityID.token(title))")
        .buttonStyle(HSPressStyle())
    }

    private var whenSection: some View {
        VStack(alignment: .leading, spacing: HSMetric.sectionGapBot) {
            HSSectionHeader(title: "When").hsGutter()
            HSRowGroup {
                DLToggleRow(icon: "play.circle.fill", tint: HS.blue,
                            title: "Has a start date",
                            subtitle: "Needed for pace tracking and the timeline",
                            isOn: $hasStart)
                if hasStart {
                    HSDivider(inset: 62)
                    DLFieldRow(icon: "calendar", tint: HS.blue, label: "Starts") {
                        DatePicker("", selection: $start, displayedComponents: .date)
                            .closesCalendarOnDayPick(start)
                            .environment(\.calendar, OrganizationRulebookContext.calendar)
                            .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                            .accessibilityIdentifier("dlEditDeadlineScreen.datePicker")
                            .labelsHidden().tint(PPColor.brand)
                    }
                }
                HSDivider(inset: 62)
                DLFieldRow(icon: "flag.checkered", tint: PPColor.brand, label: "Due") {
                    if dueToSave == nil {
                        // Empty, as on the website: a tap puts the date in (today, to change from there).
                        Button {
                            HSHaptic.select()
                            duePicked = true
                        } label: {
                            Text("No due date")
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(HS.slate2)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(HS.fill)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(HSPressStyle())
                        .accessibilityIdentifier("dlEditDeadlineScreen.noDueDate")
                        .accessibilityHint("Adds a due date")
                    } else {
                        HStack(spacing: 10) {
                            DatePicker("", selection: $due, displayedComponents: .date)
                                .closesCalendarOnDayPick(due)
                                .environment(\.calendar, OrganizationRulebookContext.calendar)
                                .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                                .accessibilityIdentifier("dlEditDeadlineScreen.datePicker2")
                                .labelsHidden().tint(PPColor.brand)
                            if let existing, existing.due == nil {
                                Button {
                                    HSHaptic.select()
                                    duePicked = false
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 18))
                                        .foregroundStyle(HS.slate2)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(HSPressStyle())
                                .accessibilityLabel("Clear due date")
                                .accessibilityIdentifier("dlEditDeadlineScreen.clearDueDate")
                            }
                        }
                    }
                }
            }
            .hsGutter()
        }
        .padding(.top, HSMetric.sectionGapTop)
    }

    private var whoSection: some View {
        VStack(alignment: .leading, spacing: HSMetric.sectionGapBot) {
            HStack {
                HSSectionHeader(title: "Who")
                Spacer()
                if !livePeople.isEmpty {
                    Button {
                        HSHaptic.select()
                        if livePeople.allSatisfy({ selectedPersonIds.contains($0.id) }) {
                            selectedPersonIds.subtract(livePeople.map(\.id))
                        } else {
                            selectedPersonIds.formUnion(livePeople.map(\.id))
                        }
                    } label: {
                        Text(livePeople.allSatisfy({ selectedPersonIds.contains($0.id) }) ? "Clear live" : "Select all live users")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(PPColor.brand)
                    }
                    .accessibilityIdentifier("dlEditDeadlineScreen.clearLive")
                    .buttonStyle(HSPressStyle())
                }
            }
            .hsGutter()

            if livePeople.isEmpty && extraPeople.isEmpty {
                Text("No people available to assign yet.")
                    .font(.system(size: 13.5))
                    .foregroundStyle(HS.slate)
                    .hsCard()
                    .hsGutter()
            } else {
                if !livePeople.isEmpty {
                    Text("Booked or tasked on this job")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundStyle(HS.slate2)
                        .hsGutter()
                    peopleList(livePeople)
                }
                if !formPeople.filter({ !$0.isLive }).isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Add extra people")
                            .font(.system(size: 11.5, weight: .bold))
                            .foregroundStyle(HS.slate2)
                        HSSearchField(placeholder: "Search everyone else", text: $extraSearch)
                    }
                    .hsGutter()
                    .padding(.top, 8)
                    peopleList(extraPeople)
                }
            }

            HSRowGroup {
                DLFieldRow(icon: "wrench.and.screwdriver.fill", tint: HS.blue, label: "Trade") {
                    Menu {
                        ForEach(offeredTrades, id: \.self) { t in
                            Button(t) { HSHaptic.select(); trade = t }
                                .accessibilityIdentifier("dlEditDeadlineScreen.row.\(t).\(AccessibilityID.token(t))")
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(trade)
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(HS.ink)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 9, weight: .black))
                                .foregroundStyle(HS.slate2)
                        }
                    }
                        .accessibilityIdentifier("dlEditDeadlineScreen.chevronDown")
                }
            }
            .hsGutter()
            .padding(.top, 8)
        }
        .padding(.top, HSMetric.sectionGapTop)
    }

    private func peopleList(_ list: [DLPerson]) -> some View {
        HSRowGroup {
            ForEach(Array(list.enumerated()), id: \.element.id) { idx, person in
                Button {
                    HSHaptic.select()
                    if selectedPersonIds.contains(person.id) {
                        selectedPersonIds.remove(person.id)
                    } else {
                        selectedPersonIds.insert(person.id)
                    }
                } label: {
                    HStack(spacing: 12) {
                        HSIconTile(systemName: selectedPersonIds.contains(person.id) ? "checkmark.circle.fill" : "circle",
                                   tint: selectedPersonIds.contains(person.id) ? PPColor.brand : HS.slate2,
                                   size: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(person.name)
                                .font(.system(size: 14.5, weight: .semibold))
                                .foregroundStyle(HS.ink)
                                .hsNoClip(2)
                            Text(person.subtitle)
                                .font(.system(size: 12))
                                .foregroundStyle(HS.slate)
                                .hsNoClip(1)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .accessibilityIdentifier("dlEditDeadlineScreen.row.\(person.id).peopleList")
                .buttonStyle(HSPressStyle())
                if idx < list.count - 1 { HSDivider(inset: 58) }
            }
        }
        .hsGutter()
    }

    private var attachSection: some View {
        VStack(alignment: .leading, spacing: HSMetric.sectionGapBot) {
            HSSectionHeader(title: "Attach").hsGutter()
            HSRowGroup {
                Button {
                    HSHaptic.tap()
                    showingFilePicker = true
                } label: {
                    DLFieldRow(icon: "paperclip", tint: HS.blue, label: "File") {
                        Text(displayedFileName)
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(HS.ink)
                            .hsNoClip(2)
                    }
                }
                .accessibilityIdentifier("dlEditDeadlineScreen.paperclip")
                .buttonStyle(HSPressStyle())
                HSDivider(inset: 62)
                Button {
                    HSHaptic.tap()
                    showingAuditPicker = true
                } label: {
                    DLFieldRow(icon: "clipboard.fill", tint: PPColor.brand, label: "Site audit") {
                        Text(selectedAuditTitle ?? "None — tap to attach one")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(HS.ink)
                            .hsNoClip(2)
                    }
                }
                .accessibilityIdentifier("dlEditDeadlineScreen.clipboardFill")
                .buttonStyle(HSPressStyle())
            }
            .hsGutter()
        }
        .padding(.top, HSMetric.sectionGapTop)
    }

    private var flagsSection: some View {
        VStack(alignment: .leading, spacing: HSMetric.sectionGapBot) {
            HSSectionHeader(title: "Priority and reminders").hsGutter()
            HSRowGroup {
                DLToggleRow(icon: "flag.fill", tint: HS.red,
                            title: "On the critical path",
                            subtitle: "Slipping this pushes the whole programme",
                            isOn: $isCritical)
                HSDivider(inset: 62)
                DLToggleRow(icon: "bell.fill", tint: HS.amber,
                            title: "Remind me",
                            subtitle: "2 days before, and on the day",
                            isOn: $reminder)
            }
            .hsGutter()
        }
        .padding(.top, HSMetric.sectionGapTop)
    }

    private var displayedFileName: String {
        if let pickedFileName, !pickedFileName.isEmpty { return pickedFileName }
        if let pendingFileName, !pendingFileName.isEmpty { return pendingFileName }
        if let existingName = existing?.fileName, !existingName.isEmpty { return existingName }
        return "None — tap to upload"
    }

    private var selectedAudit: DLSiteAuditRef? {
        siteAudits.first(where: { $0.id == selectedAuditId })
    }

    /// The title of the site audit chosen, also of one on this deadline that is not in the list any more (`deadlineFormKept`).
    private var selectedAuditTitle: String? {
        guard let selectedAuditId else { return nil }
        if let selectedAudit { return selectedAudit.title }
        guard let existing, existing.siteAuditId == selectedAuditId else { return nil }
        return existing.keptOnForm(people: people, audits: siteAudits).auditTitle
    }

    private func hydrateFromExisting() {
        guard let e = existing else { return }
        title = e.title
        presetFloors = e.floors.filter { locationPresets.contains($0) }
        let custom = e.floors.filter { !locationPresets.contains($0) }
        location = custom.joined(separator: ", ")
        locationIsCustom = !custom.isEmpty
        trade = e.trade ?? (tradeOptions.first ?? "General")
        if let stored = e.due { due = stored }
        hasStart = e.start != nil
        start = e.start ?? Date()
        // An id stored in other letters is the person offered (§1: ids compare without case).
        selectedPersonIds = Set(e.assigneeUserIds.map { id in
            people.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }?.id ?? id
        })
        isCritical = e.isCritical
        reminder = e.reminderDaysBefore != nil
        detail = e.detail ?? ""
        selectedAuditId = e.siteAuditId
        pickedFileName = e.fileName
    }

    private func builtDeadline() -> DLDeadline {
        var d = existing ?? DLDeadline(title: title, due: dueToSave)
        d.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // RULEBOOK 1.92.0 `deadlineLocationWriteFields`: the floors picked, the first one also as `location`.
        let custom = locationIsCustom
            ? location.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            : []
        var floors: [String] = []
        for floor in presetFloors + custom where !floors.contains(where: { $0.caseInsensitiveCompare(floor) == .orderedSame }) {
            floors.append(floor)
        }
        let fields = CanonicalBusinessEngine.deadlineLocationWriteFields(floors) ?? (location: floors.first ?? "", locations: floors)
        d.locations = fields.locations
        d.location = fields.location.isEmpty ? nil : fields.location
        d.trade = trade
        d.detail = detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : detail
        d.start = hasStart ? start : nil
        d.due = dueToSave
        d.isCritical = isCritical
        d.reminderDaysBefore = reminder ? 2 : nil
        d.contextKind = contextKind
        d.projectId = projectId ?? d.projectId
        if d.createdByUserId.isEmpty { d.createdByUserId = createdByUserId }
        let chosen = formPeople.filter { selectedPersonIds.contains($0.id) }
        d.assigneeUserIds = chosen.map(\.id)
        d.assignees = chosen.map(\.name)
        d.siteAuditId = selectedAuditId
        d.siteAuditTitle = selectedAudit?.title ?? (selectedAuditId == nil ? nil : existing?.siteAuditTitle)
        if let pickedFileName {
            d.fileName = pickedFileName
        }
        if existing == nil {
            var history: [DLChange] = [
                DLChange(at: Date(), author: authorName, kind: .created(due: dueToSave))
            ]
            if !chosen.isEmpty {
                history.insert(DLChange(at: Date(), author: authorName, kind: .assigned(to: chosen.map(\.name).joined(separator: ", "))), at: 0)
            }
            d.history = history
        } else if let existing, Set(existing.assigneeUserIds.map { $0.lowercased() }) != Set(selectedPersonIds.map { $0.lowercased() }),
                  !chosen.isEmpty {
            d.history.insert(DLChange(at: Date(), author: authorName, kind: .assigned(to: chosen.map(\.name).joined(separator: ", "))), at: 0)
        }
        if let audit = selectedAudit, existing?.siteAuditId != selectedAuditId {
            d.history.insert(DLChange(at: Date(), author: authorName, kind: .siteAuditAttached(name: audit.title)), at: 0)
        }
        return d
    }
}

struct DLSiteAuditAttachSheet: View {
    let audits: [DLSiteAuditRef]
    @Binding var selectedId: UUID?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HSNavBar(title: "Attach site audit",
                     subtitle: "One per deadline",
                     onBack: { dismiss() },
                     backSymbol: "xmark") { EmptyView() }
                .modifier(DLNavyBand())

            VStack(spacing: 0) {
                if audits.isEmpty {
                    HSEmptyState(icon: "clipboard",
                                 title: "No site audits yet",
                                 message: "Create a site audit on this job first, then attach it here.")
                        .hsGutter()
                        .padding(.top, 24)
                    Spacer()
                } else {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 10) {
                            ForEach(audits) { audit in
                                let selected = selectedId == audit.id
                                HStack(alignment: .center, spacing: 10) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(audit.typeLabel)
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundStyle(HS.ink)
                                            Text(audit.title)
                                                .font(.system(size: 13, weight: .bold))
                                                .foregroundStyle(HS.ink)
                                                .hsNoClip(2)
                                        }
                                        Text(audit.jobLine)
                                            .font(.system(size: 12))
                                            .foregroundStyle(HS.slate)
                                            .hsNoClip(1)
                                        Text("\(audit.authorName) · \(audit.itemCount) item\(audit.itemCount == 1 ? "" : "s") · \(DLFormat.organisationDay(audit.date))")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(HS.slate2)
                                            .hsNoClip(1)
                                    }
                                    Spacer(minLength: 8)
                                    Button {
                                        HSHaptic.select()
                                        selectedId = selected ? nil : audit.id
                                    } label: {
                                        Image(systemName: selected ? "checkmark.circle.fill" : "plus.circle.fill")
                                            .font(.system(size: 28, weight: .semibold))
                                            .foregroundStyle(selected ? PPColor.brand : HS.slate2)
                                    }
                                    .accessibilityIdentifier("dlSiteAuditAttach.row.\(audit.id)")
                                    .buttonStyle(HSPressStyle())
                                    .accessibilityLabel(selected ? "Remove site audit" : "Attach site audit")
                                }
                                .hsCard()
                            }
                        }
                        .hsGutter()
                        .padding(.top, 8)
                        .padding(.bottom, 24)
                    }
                }
            }
            .modifier(DLDeadlinesContentSheet())

            HSBottomBar {
                Button {
                    HSHaptic.success()
                    dismiss()
                } label: {
                    Text(selectedId == nil ? "Done" : "Use this site audit")
                }
                .accessibilityIdentifier("dlSiteAuditAttach.done")
                .buttonStyle(HSFilledButton(tone: .blue))
            }
        }
        .background(PPColor.page.ignoresSafeArea())
    }
}

// =====================================================================
// MARK: - Navy header + light sheet (visual only, Deadlines screens)
// =====================================================================

/// Site name, job number and kind (as the old context hero showed) plus the one rulebook summary line
/// (`deadlineSummaryLine`, FIXES I7: no second set of counts). Labels only, no actions.
private struct DLNavyContextHeader: View {
    let contextName: String
    let contextRef: String
    let contextKind: String
    let summary: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                PPNavyPageTitle(
                    eyebrow: "\(contextRef) · \(contextKind)",
                    title: contextName
                )
                Spacer(minLength: 8)
                PPIconTile(symbol: "calendar.badge.clock", family: .plan, size: 40)
            }

            if !summary.isEmpty {
                Text(summary)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(PPColor.onNavySecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("dlDeadlinesScreen.summary")
            }
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 4)
    }
}

/// Navy strip behind a sub-screen's existing HSNavBar, so the light sheet below
/// slides over it like the main Deadlines page. Visual only.
private struct DLNavyBand: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(.bottom, PPMetrics.contentOverlap)
            .frame(maxWidth: .infinity, alignment: .leading)
            .ppNavyHeader()
    }
}

/// Light rounded sheet that slides up over the navy header (Home / H&S style). Visual only.
private struct DLDeadlinesContentSheet: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(PPColor.page)
            .clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: PPMetrics.contentCornerRadius,
                    topTrailingRadius: PPMetrics.contentCornerRadius,
                    style: .continuous
                )
            )
            .padding(.top, -PPMetrics.contentOverlap)
    }
}

// =====================================================================
// MARK: - Previews
// =====================================================================

#if DEBUG

/// Holds a live store so the sheet previews get a real object to mutate.
private struct DLPreviewHost<Content: View>: View {
    @StateObject private var store = DLStore()
    let build: (DLStore) -> Content
    var body: some View { build(store) }
}

#Preview("Deadlines — list") {
    DLPreviewHost { store in
        DLDeadlinesScreen(store: store)
    }
}

#Preview("Deadlines — dark") {
    DLPreviewHost { store in
        DLDeadlinesScreen(store: store)
            .preferredColorScheme(.dark)
    }
}

#Preview("Deadlines — Small Work") {
    DLPreviewHost { store in
        DLDeadlinesScreen(store: store,
                          contextName: "Lancelot Place",
                          contextRef: "SW118",
                          contextKind: "Small Work")
    }
}

#Preview("Detail sheet") {
    DLPreviewHost { store in
        DLDeadlineDetailSheet(item: store.items[0], store: store)
    }
}

#Preview("Reschedule") {
    DLPreviewHost { store in
        DLRescheduleSheet(item: store.items[2], store: store)
    }
}

#Preview("New deadline") {
    DLEditDeadlineScreen(people: [
        DLPerson(id: "1", name: "Dan Whelan", subtitle: "Booked · Plumbing", isLive: true),
        DLPerson(id: "2", name: "Marek Kowal", subtitle: "Tasked · Plumbing", isLive: true),
        DLPerson(id: "3", name: "Ellie Marsh", subtitle: "Manager", isLive: false)
    ])
}
#endif
