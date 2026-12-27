//
//  MaterialsProjectListUI.swift
//  Project Planner
//

import SwiftUI

struct MaterialsWeekNavigator: View {
    @Binding var currentWeek: Date
    let weekRangeLabel: String
    let weekItemCount: Int

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Button { shiftWeek(-1) } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
                .accessibilityLabel("Previous week")
                .accessibilityIdentifier("materialsWeekNavigator.back")
                Spacer(minLength: 4)
                VStack(spacing: 2) {
                    Text(weekRangeLabel)
                        .font(.system(.headline, design: .rounded))
                        .fontWeight(.bold)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text("\(weekItemCount) item\(weekItemCount == 1 ? "" : "s") this week")
                        .font(.footnote)
                        .monospacedDigit()
                        .foregroundStyle(PPColor.onNavySecondary)
                }
                Spacer(minLength: 4)
                Button { shiftWeek(1) } label: {
                    Image(systemName: "chevron.right")
                }
                .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
                .accessibilityLabel("Next week")
                .accessibilityIdentifier("materialsWeekNavigator.chevronRight")
            }
        }
        .padding(.horizontal, PPMetrics.screenGutter)
    }

    private func shiftWeek(_ delta: Int) {
        if let next = OrganizationRulebookContext.calendar.date(byAdding: .day, value: delta * 7, to: currentWeek) {
            currentWeek = next
        }
    }
}

struct MaterialsDayStrip: View {
    @Binding var selectedDate: Date
    let weekDays: [Date]
    let materials: [MaterialItem]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(weekDays, id: \.self) { day in
                let isSelected = MaterialsDay.same(day, selectedDate)
                let hasItems = materials.contains { MaterialsDay.same($0.date, day) }
                Button { selectedDate = day } label: {
                    VStack(spacing: 3) {
                        Text(shortWeekday(day))
                            .font(.caption2.weight(.semibold))
                            .opacity(isSelected ? 0.85 : 1)
                        Text("\(OrganizationRulebookContext.calendar.component(.day, from: day))")
                            .font(.system(.headline, design: .rounded))
                            .fontWeight(.bold)
                            .monospacedDigit()
                    }
                    .foregroundStyle(isSelected ? PPColor.navy : (hasItems ? Color.white : PPColor.onNavySecondary))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .background {
                        if isSelected {
                            Color.white
                        } else if hasItems {
                            PPColor.onNavyFill
                        } else {
                            Color.clear
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(PPColor.onNavyStroke, lineWidth: isSelected ? 0 : 0.5)
                    )
                    .overlay(alignment: .topTrailing) {
                        if hasItems && !isSelected {
                            Circle()
                                .fill(PPColor.warningAmber)
                                .frame(width: 6, height: 6)
                                .offset(x: -4, y: 4)
                        }
                    }
                }
                .accessibilityIdentifier("materialsDayStrip.row.\(day)")
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, PPMetrics.screenGutter)
    }

    private func shortWeekday(_ date: Date) -> String {
        MaterialsDay.formatter("EEE").string(from: date)
    }
}

struct MaterialsLineCard: View {
    let material: MaterialItem
    let canManage: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 13) {
                PPIconTile(symbol: "shippingbox.fill", family: .trade, size: PPMetrics.menuIcon)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(material.material)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            if !material.subtitleLine.isEmpty {
                                Text(material.subtitleLine)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 8)
                        MaterialsQuantityBadge(text: material.quantityText)
                    }
                    HStack(spacing: 6) {
                        MaterialsStatusPill(status: material.status)
                        Text(metaLine)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
        }
        .accessibilityIdentifier("materialsLineCard.\(AccessibilityID.token(metaLine))")
        .buttonStyle(PPPressableButtonStyle())
        .allowsHitTesting(canManage)
        .opacity(canManage ? 1 : 0.92)
    }

    private var metaLine: String {
        if material.status == .draft {
            return "Not yet sent"
        }
        let who = material.editedBy ?? material.addedBy
        if let sent = material.lastSentAt {
            return "\(who) · \(sent.formatted(.relative(presentation: .named)))"
        }
        return who
    }
}

struct MaterialsDraftSendBanner: View {
    let draftCount: Int
    var cutOffLabel: String?
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                PPIconTile(symbol: "paperplane.fill", family: .plan, size: PPMetrics.chipIcon)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Draft ready to send")
                        .font(.subheadline.weight(.semibold))
                    if let cutOffLabel {
                        Text(cutOffLabel)
                            .font(.caption)
                            .opacity(0.7)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .opacity(0.6)
            }
            .foregroundStyle(.white)
            .padding(14)
            .background(PPNavyBackdrop())
            // Clip the whole banner: the backdrop's glow is a fixed 300pt circle and would spill over the list.
            .clipShape(RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
        }
        .accessibilityIdentifier("materialsDraftSendBanner.paperplaneFill")
        .buttonStyle(PPPressableButtonStyle())
    }
}

struct OperativeMaterialsPanel: View {
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var smartCache: SmartCacheService

    let project: Project
    /// This job's materials could not be read: an empty day says that, never that there is nothing.
    let listNotRead: Bool
    @Binding var selectedDate: Date
    @Binding var currentWeek: Date
    @Binding var materials: [MaterialItem]

    @State private var showingAddMaterial = false
    @State private var showingHistory = false
    @State private var editingMaterial: MaterialItem?
    @State private var deleteErrorMessage = ""
    @State private var showingDeleteErrorAlert = false

    private var dayMaterials: [MaterialItem] {
        materials.filter { MaterialsDay.same($0.date, selectedDate) }
            .sorted { $0.addedAt > $1.addedAt }
    }

    /// Admins and managers only, never operative mode (`canViewMaterialOrderHistory`). Not the Wholesalers toggle.
    private var canViewQuoteOrderHistory: Bool {
        guard let user = userStore.displayUser else { return false }
        return CanonicalBusinessEngine.canViewMaterialOrderHistory(UserStore.staffAccountRole(for: user))
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 14) {
                MaterialsWeekNavigator(
                    currentWeek: $currentWeek,
                    weekRangeLabel: MaterialsWeekHelpers.weekRangeString(for: currentWeek),
                    weekItemCount: MaterialsWeekHelpers.itemsThisWeek(materials, week: currentWeek)
                )
                MaterialsDayStrip(
                    selectedDate: $selectedDate,
                    weekDays: MaterialsWeekHelpers.weekDays(containing: currentWeek),
                    materials: materials
                )
            }
            .padding(.top, 12)
            .padding(.bottom, PPMetrics.headerBottomPadding)
            .frame(maxWidth: .infinity)
            .ppNavyHeader()

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text(dayTitle)
                        .font(.system(.headline, design: .rounded))
                        .fontWeight(.bold)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Spacer(minLength: 4)
                    if canViewQuoteOrderHistory {
                        Button("Quote/Order History") {
                            showingHistory = true
                        }
                        .accessibilityIdentifier("operativeMaterialsPanel.quoteOrderHistory")
                        .font(.footnote.weight(.semibold))
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .tint(MaterialsOrderingTheme.muted)
                    }
                    Button { showingAddMaterial = true } label: {
                        Label("Add", systemImage: "plus")
                            .font(.footnote.weight(.semibold))
                    }
                    .accessibilityIdentifier("operativeMaterialsPanel.add")
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(.capsule)
                    .tint(MaterialsOrderingTheme.primary)
                }
                .padding(.horizontal, 2)
                .padding(.top, 18)
                .padding(.bottom, 10)

                ScrollView {
                    VStack(spacing: 10) {
                        if dayMaterials.isEmpty {
                            Text(listNotRead
                                ? "\(ListNotRead.title("", list: "materials", notRead: true))\n\(ListNotRead.message("", notRead: true))"
                                : "No materials for this day")
                                .font(.subheadline)
                                .multilineTextAlignment(.center)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 40)
                        } else {
                            ForEach(dayMaterials) { material in
                                let canManage = materialCanBeManagedByCurrentUser(material, userStore: userStore, firebaseBackend: firebaseBackend)
                                MaterialsLineCard(material: material, canManage: canManage) {
                                    if canManage { editingMaterial = material }
                                }
                                .contextMenu {
                                    if canManage {
                                        Button(role: .destructive) {
                                            deleteMaterial(material)
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                            .disabled(!OfflinePolicy.isEnabled(.deleteMaterialLine, isOnline: smartCache.isOnline))
                                            .accessibilityIdentifier("operativeMaterialsPanel.row.\(material.id).delete")
                                    }
                                }
                            }
                        }
                    }
                    .padding(.bottom, 24)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .ppContentSheet()
        }
        .background(PPColor.page.ignoresSafeArea())
        .sheet(isPresented: $showingAddMaterial) {
            MaterialsAddWithCatalogueSheet(project: project, date: selectedDate, canSendQuoteOrOrder: false)
                .environmentObject(userStore)
                .environmentObject(firebaseBackend)
        }
        .sheet(item: $editingMaterial) { material in
            MaterialsAddWithCatalogueSheet(project: project, date: material.date, existingMaterial: material, canSendQuoteOrOrder: false)
                .environmentObject(userStore)
                .environmentObject(firebaseBackend)
        }
        .sheet(isPresented: $showingHistory) {
            MaterialsOrderHistorySheet(project: project)
                .environmentObject(firebaseBackend)
        }
        .alert("Could Not Delete Material", isPresented: $showingDeleteErrorAlert) {
            Button("OK", role: .cancel) { }
                .accessibilityIdentifier("operativeMaterialsPanel.ok")
        } message: {
            Text(deleteErrorMessage)
        }
    }

    private var dayTitle: String {
        "\(MaterialsDay.formatter("d MMM").string(from: selectedDate)) · \(dayMaterials.count) item\(dayMaterials.count == 1 ? "" : "s")"
    }

    private func deleteMaterial(_ material: MaterialItem) {
        guard let organizationId = MaterialOfflineService.resolvedOrganizationId(firebaseBackend: firebaseBackend) else { return }
        Task {
            do {
                _ = try await MaterialOfflineService.deleteMaterial(
                    material.id,
                    projectId: project.id,
                    organizationId: organizationId,
                    firebaseBackend: firebaseBackend,
                    isOnline: smartCache.isOnline
                )
                await MainActor.run {
                    materials.removeAll { $0.id == material.id }
                    Feedback.saved(true)
                }
                NotificationCenter.default.post(name: NSNotification.Name("reloadMaterials"), object: nil)
            } catch {
                await MainActor.run {
                    deleteErrorMessage = error.localizedDescription
                    showingDeleteErrorAlert = true
                    Feedback.saved(false)
                }
            }
        }
    }
}

enum MaterialsWeekHelpers {
    /// Monday–Sunday in the organisation zone (rulebook §1: the week starts on Monday), never the phone's locale week.
    static func weekDays(containing date: Date, calendar: Calendar = OrganizationRulebookContext.calendar) -> [Date] {
        guard let weekInterval = calendar.dateInterval(of: .weekOfYear, for: date) else { return [] }
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: weekInterval.start) }
    }

    static func weekRangeString(for week: Date, calendar: Calendar = OrganizationRulebookContext.calendar) -> String {
        let days = weekDays(containing: week, calendar: calendar)
        guard let first = days.first, let last = days.last else { return "" }
        let f = MaterialsDay.formatter("d MMM yyyy")
        f.timeZone = calendar.timeZone
        return "\(calendar.component(.day, from: first)) – \(f.string(from: last))"
    }

    static func itemsThisWeek(_ materials: [MaterialItem], week: Date, calendar: Calendar = OrganizationRulebookContext.calendar) -> Int {
        let days = Set(weekDays(containing: week, calendar: calendar).map { calendar.startOfDay(for: $0) })
        return materials.filter { days.contains(calendar.startOfDay(for: $0.date)) }.count
    }
}

/// Materials screens work in organisation days (rulebook §1: one business time zone, never the phone's): the week
/// strip, the selected day, the lines on a day and their labels.
enum MaterialsDay {
    /// Same organisation day (`OrganizationRulebookContext.dayKey`).
    static func same(_ a: Date, _ b: Date) -> Bool {
        OrganizationRulebookContext.dayKey(a) == OrganizationRulebookContext.dayKey(b)
    }

    /// A label formatter in the organisation zone.
    static func formatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.timeZone = OrganizationRulebookContext.timeZone
        f.dateFormat = format
        return f
    }
}

struct MaterialsOrderHistorySheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var firebaseBackend: FirebaseBackend

    let project: Project
    @State private var records: [MaterialSendRecord] = []
    @State private var expandedRecordIds: Set<UUID> = []
    @State private var isLoading = true
    @State private var loadErrorMessage: String?

    /// Every send for this job, newest first, as web `ProjectMaterialsSection` lists `materialSendRecords`.
    private var jobRecords: [MaterialSendRecord] {
        records.sorted { $0.sentAt > $1.sentAt }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    Text("Every quote and order sent for this job")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(PPColor.onNavySecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, PPMetrics.screenGutter)
                        .padding(.top, 12)
                        .padding(.bottom, PPMetrics.headerBottomPadding)
                        .ppNavyHeader()

                    VStack(alignment: .leading, spacing: 12) {
                        if isLoading {
                            ProgressView()
                                .frame(maxWidth: .infinity)
                                .padding(.top, 40)
                        } else if let loadErrorMessage {
                            VStack(spacing: 8) {
                                PPIconTile(symbol: "exclamationmark.triangle.fill", family: .alert, size: PPMetrics.quickActionIcon, lifted: true)
                                Text("Could not load history")
                                    .font(.system(.headline, design: .rounded))
                                    .fontWeight(.bold)
                                Text(loadErrorMessage)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(20)
                            .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
                        } else if jobRecords.isEmpty {
                            VStack(spacing: 8) {
                                PPIconTile(symbol: "clock.arrow.circlepath", family: .plan, size: PPMetrics.quickActionIcon, lifted: true)
                                Text("No quotes or orders for this job yet")
                                    .font(.system(.headline, design: .rounded))
                                    .fontWeight(.bold)
                                    .multilineTextAlignment(.center)
                                Text("When you send a quote or order to a wholesaler, it appears here.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 28)
                            .padding(.horizontal, 16)
                            .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
                        } else {
                            ForEach(jobRecords) { record in
                                historyTimelineCard(record)
                            }
                        }
                    }
                    .padding(.top, 18)
                    .padding(.bottom, 24)
                    .ppContentSheet()
                }
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Quote & order history")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("materialsOrderHistory.close")
                }
            }
            .task { await loadHistory() }
            .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("materialSendHistoryDidChange"))) { _ in
                Task { await loadHistory() }
            }
            // Live while open: an order or quote sent from web for this job appears without reopening.
            .task { listenToSendRecords() }
            .onDisappear { firebaseBackend.stopLiveListener(key: "materialSendRecords") }
        }
        .presentationDetents([.medium, .large])
    }

    private func listenToSendRecords() {
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        firebaseBackend.listenMaterialSendRecords(organizationId: organizationId, projectId: project.id) { live in
            // An empty answer may be records stored under another job-id form; `loadHistory` has that fallback.
            if live.isEmpty {
                if !records.isEmpty { Task { await loadHistory() } }
                return
            }
            records = live
            isLoading = false
            loadErrorMessage = nil
        }
    }

    private func loadHistory() async {
        await MainActor.run {
            isLoading = true
            loadErrorMessage = nil
        }
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            await MainActor.run {
                isLoading = false
                loadErrorMessage = "No organisation selected."
            }
            return
        }
        do {
            var loaded = try await firebaseBackend.loadMaterialSendRecords(
                organizationId: organizationId,
                projectId: project.id
            )
            if loaded.isEmpty {
                let all = try await firebaseBackend.loadAllMaterialSendRecords(organizationId: organizationId)
                loaded = all.filter { $0.projectId == project.id }
            }
            await MainActor.run {
                records = loaded
                isLoading = false
            }
        } catch {
            await MainActor.run {
                isLoading = false
                records = []
                loadErrorMessage = error.localizedDescription
            }
            print("🔥🔥🔥 DEBUG: loadMaterialSendRecords failed: \(error.localizedDescription)")
        }
    }

    @ViewBuilder
    private func historyTimelineCard(_ record: MaterialSendRecord) -> some View {
        let isExpanded = expandedRecordIds.contains(record.id)
        let isQuote = record.requestType == .quote
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if isExpanded { expandedRecordIds.remove(record.id) }
                else { expandedRecordIds.insert(record.id) }
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    PPIconTile(
                        symbol: isQuote ? "doc.text.fill" : "shippingbox.fill",
                        family: isQuote ? .plan : .sites,
                        size: PPMetrics.menuIcon
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(isQuote ? "QUOTE" : "ORDER")
                                .font(.caption2.weight(.bold))
                                .tracking(0.4)
                                .foregroundStyle(isQuote ? PPFamily.plan.bottom : PPFamily.sites.bottom)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background((isQuote ? PPFamily.plan.top : PPFamily.sites.top).opacity(0.16))
                                .clipShape(Capsule())
                            Spacer()
                            Text(record.sentAt.organizationText(date: .abbreviated, time: .shortened))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        Text("\(record.itemCountLabel) · sent by \(record.sentBy)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(recipientSummary(record))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(isExpanded ? nil : 2)
                            .multilineTextAlignment(.leading)
                        if let required = record.requiredDeliverySummary {
                            Text(required)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(MaterialsOrderingTheme.ink)
                                .multilineTextAlignment(.leading)
                        }
                        if !isExpanded, !record.lines.isEmpty {
                            Text(record.lines.map(\.name).joined(separator: " · "))
                                .font(.system(size: 12))
                                .foregroundStyle(MaterialsOrderingTheme.ink)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MaterialsOrderingTheme.muted)
                }
                .padding(14)
            }
            .accessibilityIdentifier("materialsOrderHistory.quote")
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("SENT TO")
                            .font(.caption.weight(.semibold))
                            .tracking(0.8)
                            .foregroundStyle(.secondary)
                        ForEach(record.recipients, id: \.email) { recipient in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(recipient.name)
                                    .font(.system(size: 13, weight: .semibold))
                                Text(recipient.email)
                                    .font(.system(size: 12))
                                    .foregroundStyle(MaterialsOrderingTheme.muted)
                                if let firm = recipient.wholesalerName, !firm.isEmpty {
                                    Text(firm)
                                        .font(.system(size: 11))
                                        .foregroundStyle(MaterialsOrderingTheme.primary)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(PPColor.well)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("MATERIALS ON THIS \(record.requestTypeLabel.uppercased())")
                            .font(.caption.weight(.semibold))
                            .tracking(0.8)
                            .foregroundStyle(.secondary)
                        ForEach(record.lines, id: \.materialId) { line in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(line.name)
                                        .font(.system(size: 13, weight: .medium))
                                }
                                Spacer()
                                // RULEBOOK 1.48.0 `materialSendLineText`: the text it was sent with, never re-rendered.
                                Text(line.historyText)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(MaterialsOrderingTheme.primary)
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 14)
            }
        }
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
    }

    private func recipientSummary(_ record: MaterialSendRecord) -> String {
        let names = record.recipients.map { recipient in
            if let firm = recipient.wholesalerName, !firm.isEmpty {
                return "\(recipient.name) (\(firm))"
            }
            return recipient.name
        }
        if names.isEmpty { return "No recipients recorded" }
        if names.count <= 2 { return "To: " + names.joined(separator: ", ") }
        return "To: \(names.prefix(2).joined(separator: ", ")) +\(names.count - 2) more"
    }
}

/// RULEBOOK 1.48.0 §28: the quantity, the order unit (`MATERIAL_ORDER_UNITS`, labelled from
/// `MATERIAL_ORDER_UNIT_DETAILS`) and "What's in one" (amount + a measure the unit offers; hidden for Metre). Replaces the
/// old Type + Length + Length unit inputs. Layout only — the checks are `materialQuantityError` / `materialContentError`
/// (`MaterialQuantityDraft.validationError`).
struct MaterialsOrderUnitRow: View {
    @Binding var draft: MaterialQuantityDraft

    private var details: [String: MaterialOrderUnitDetail] { CanonicalBusinessEngine.materialOrderUnitDetails }
    private var detail: MaterialOrderUnitDetail? { details[draft.orderUnit] }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("QUANTITY")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MaterialsOrderingTheme.muted)
                    TextField("1", text: $draft.quantityText)
                        .accessibilityIdentifier("materialsQuantityType.n1")
                        .keyboardType(detail?.decimalQuantity == true ? .decimalPad : .numberPad)
                        .font(.system(size: 14, weight: .medium))
                        .padding(10)
                        .background(MaterialsOrderingTheme.cardBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("ORDER UNIT")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MaterialsOrderingTheme.muted)
                    Picker("Order unit", selection: $draft.orderUnit) {
                        ForEach(CanonicalBusinessEngine.materialOrderUnits, id: \.self) { unit in
                            Text(details[unit]?.label ?? unit).tag(unit)
                        }
                    }
                    .accessibilityIdentifier("materialsQuantityType.picker")
                    .pickerStyle(.menu)
                    .padding(10)
                    .frame(maxWidth: .infinity)
                    .background(MaterialsOrderingTheme.cardBackground)
                    .clipShape(RoundedRectangle(cornerRadius: 11))
                }
            }
            if let hint = detail?.hint, !hint.isEmpty {
                Text(hint)
                    .font(.system(size: 11))
                    .foregroundStyle(MaterialsOrderingTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let measures = detail?.measures, !measures.isEmpty {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("WHAT'S IN ONE (OPTIONAL)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(MaterialsOrderingTheme.muted)
                        TextField("e.g. 50", text: $draft.contentAmountText)
                            .accessibilityIdentifier("materialsOrderUnit.contentAmount")
                            .keyboardType(.decimalPad)
                            .font(.system(size: 14, weight: .medium))
                            .padding(10)
                            .background(MaterialsOrderingTheme.cardBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 11))
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("MEASURE")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(MaterialsOrderingTheme.muted)
                        Picker("Measure", selection: Binding(
                            get: { draft.contentMeasure ?? measures.first ?? "" },
                            set: { draft.contentMeasure = $0 }
                        )) {
                            ForEach(measures, id: \.self) { measure in
                                Text(measure).tag(measure)
                            }
                        }
                        .accessibilityIdentifier("materialsOrderUnit.contentMeasure")
                        .pickerStyle(.menu)
                        .padding(10)
                        .frame(maxWidth: .infinity)
                        .background(MaterialsOrderingTheme.cardBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                    }
                }
            }
        }
        .onChange(of: draft.orderUnit) { _, _ in draft.fitMeasureToUnit() }
    }
}

/// RULEBOOK 1.48.0: the quantity as `materialLineText` prints it ("2no 50m drums").
struct MaterialsQuantityBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(.primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(MaterialsOrderingTheme.primaryTint)
            .clipShape(Capsule())
    }
}

struct MaterialsStatusPill: View {
    let status: MaterialWorkflowStatus

    var body: some View {
        Text(status.displayLabel.uppercased())
            .font(.caption2.weight(.bold))
            .tracking(0.4)
            .foregroundStyle(palette.foreground)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(palette.background)
            .clipShape(Capsule())
    }

    private var palette: (foreground: Color, background: Color) {
        switch status {
        case .draft:
            return (MaterialsOrderingTheme.muted, PPColor.well)
        case .sentForQuote:
            return (.white, MaterialsOrderingTheme.primary)
        case .ordered:
            return (.white, MaterialsOrderingTheme.success)
        }
    }
}
