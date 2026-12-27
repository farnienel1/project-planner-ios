//
//  WholesalersRevampViews.swift
//  Project Planner
//
//  Visual redesign per WHOLESALERS_SPEC.md / wholesalers.html
//

import SwiftUI

enum WholesalersTheme {
    // PP "people" family (indigo) and PP surfaces.
    static let indigo = PPFamily.people.top
    static let indigoDeep = PPFamily.people.bottom
    static let pageBackground = PPColor.page
    static let card = PPColor.card
    static let ink = ProjectWorksRevampColors.ink
    static let inkSoft = ProjectWorksRevampColors.muted
    static let inkMut = ProjectWorksRevampColors.muted
    static let border = ProjectWorksRevampColors.border
    static let chipIndigoBg = ProjectWorksRevampColors.jobTypePillBg
    static let chipBlueBg = AppAdaptiveColor.dynamic(
        light: AppAdaptiveColor.rgb(0.902, 0.941, 0.988),
        dark: AppAdaptiveColor.rgb(0.110, 0.173, 0.247)
    )
    static let chipGreenBg = AppAdaptiveColor.dynamic(
        light: AppAdaptiveColor.rgb(0.882, 0.969, 0.929),
        dark: AppAdaptiveColor.rgb(0.090, 0.220, 0.165)
    )
    static let chipAmberBg = AppAdaptiveColor.dynamic(
        light: AppAdaptiveColor.rgb(0.992, 0.933, 0.859),
        dark: AppAdaptiveColor.rgb(0.239, 0.180, 0.090)
    )
    static let green = ProjectWorksRevampColors.activeGreen
}

// MARK: - List

struct WholesalersListContent: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend

    var presentedAsSheet: Bool = false
    @Binding var wholesalers: [Wholesaler]
    /// The last read failed: an empty list says so, never "No wholesalers yet".
    @Binding var listNotRead: Bool
    @State private var searchText = ""
    @State private var showingAdd = false
    @State private var sendRecords: [MaterialSendRecord] = []

    private var filtered: [Wholesaler] { Wholesaler.shown(wholesalers, query: searchText) }

    private var totalContacts: Int {
        wholesalers.reduce(0) { $0 + $1.contacts.count }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                summaryBanner
                VStack(alignment: .leading, spacing: 14) {
                    addWholesalerButton
                    searchField
                    if filtered.isEmpty {
                        emptyState
                    } else {
                        ForEach(filtered) { wholesaler in
                            NavigationLink(value: wholesaler.id) {
                                WholesalerListCard(wholesaler: wholesaler)
                            }
                            .accessibilityIdentifier("wholesalersListContent.row.\(wholesaler.id)")
                            .buttonStyle(PPPressableButtonStyle())
                        }
                    }
                }
                .padding(.top, 18)
                .padding(.bottom, 24)
                .ppContentSheet()
            }
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationDestination(for: UUID.self) { wholesalerId in
            if let wholesaler = wholesalers.first(where: { $0.id == wholesalerId }) {
                WholesalerDetailView(
                    wholesaler: wholesaler,
                    sendRecords: sendRecords,
                    onUpdated: { Task { await reload() } }
                )
                .environmentObject(userStore)
                .environmentObject(firebaseBackend)
            } else {
                EmptyView()
            }
        }
        .navigationTitle("Wholesalers")
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button("Done") {
                    if presentedAsSheet {
                        dismiss()
                    } else {
                        NotificationCenter.default.post(name: NSNotification.Name("goBackToPreviousTab"), object: nil)
                    }
                }
                .accessibilityIdentifier("wholesalersListContent.done")
                .fontWeight(.semibold)
                .foregroundStyle(.white)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingAdd = true } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
                .accessibilityLabel("Add wholesaler")
                .accessibilityIdentifier("wholesalersListContent.add")
            }
        }
        .sheet(isPresented: $showingAdd) {
            WholesalerEditorSheet(mode: .create, wholesaler: nil, isPresented: $showingAdd) {
                Task { await reload() }
            }
            .environmentObject(userStore)
            .environmentObject(firebaseBackend)
        }
        .task(id: firebaseBackend.currentOrganization?.firestoreDocumentId ?? "") {
            guard !(firebaseBackend.currentOrganization?.firestoreDocumentId ?? "").isEmpty else { return }
            await reload()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("reloadWholesalers"))) { _ in
            Task { await reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("materialSendHistoryDidChange"))) { _ in
            Task { await reloadSendRecords() }
        }
    }

    func reload() async {
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        do {
            let read = try await firebaseBackend.loadWholesalersReportingServer(organizationId: organizationId)
            wholesalers = read.wholesalers
            listNotRead = ListNotRead.notRead(rows: read.wholesalers.count, fromServer: read.fromServer)
            await reloadSendRecords()
        } catch {
            listNotRead = true
            logAndReportError("Error loading wholesalers: \(error.localizedDescription)")
        }
    }

    private func reloadSendRecords() async {
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        do {
            let all = try await firebaseBackend.loadAllMaterialSendRecords(organizationId: organizationId)
            await MainActor.run { sendRecords = all }
        } catch {
            logAndReportError("Error loading send records: \(error.localizedDescription)")
        }
    }

    private var addWholesalerButton: some View {
        PPGroupedCard {
            Button { showingAdd = true } label: {
                PPMenuRowLabel(title: "Add wholesaler", symbol: "plus", family: .people)
            }
            .accessibilityIdentifier("wholesalersListContent.plusCircleFill")
            .buttonStyle(PPMenuRowButtonStyle())
        }
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    /// Home-style navy header with the counts the old banner showed.
    private var summaryBanner: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                Text("YOUR WHOLESALERS")
                    .font(.caption2.weight(.semibold))
                    .tracking(1.1)
                    .foregroundStyle(PPColor.onNavySecondary)
                Spacer()
                PPIconTile(symbol: "building.2.fill", family: .people, size: PPMetrics.quickCreateIcon)
            }
            HStack(alignment: .top, spacing: 12) {
                PPStat(value: "\(wholesalers.count)", label: "Wholesaler\(wholesalers.count == 1 ? "" : "s")")
                PPStatDivider()
                PPStat(value: "\(totalContacts)", label: "Contact\(totalContacts == 1 ? "" : "s")")
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 12)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(WholesalersTheme.inkMut)
            TextField("Search by name, trade or contact…", text: $searchText)
                .accessibilityIdentifier("wholesalersListContent.searchByNameTradeOrContact")
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            PPIconTile(symbol: "building.2.fill", family: .people, size: PPMetrics.quickActionIcon, lifted: true)
            Text(ListNotRead.title("No wholesalers yet", list: "wholesalers", notRead: listNotRead, hidden: !wholesalers.isEmpty))
                .font(.system(.title3, design: .rounded))
                .fontWeight(.bold)
            Text(ListNotRead.message("Add your first wholesaler to send material orders and quote requests from your projects.", notRead: listNotRead, hidden: !wholesalers.isEmpty))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button { showingAdd = true } label: {
                Text("+ Add Wholesaler")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 14)
                    .background(PPColor.brand, in: Capsule())
            }
            .accessibilityIdentifier("wholesalersListContent.addWholesaler")
            .buttonStyle(PPPressableButtonStyle())
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private func openMail(for wholesaler: Wholesaler, quote: Bool) {
        guard let contact = wholesaler.primaryContact,
              !contact.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let url = URL(string: "mailto:\(contact.email)") else { return }
        UIApplication.shared.open(url)
    }
}

private struct WholesalerListCard: View {
    let wholesaler: Wholesaler

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 13) {
                Text(WholesalerFormatting.monogram(for: wholesaler.name))
                    .font(.system(size: 18, weight: .heavy))
                    .foregroundStyle(.white)
                    .frame(width: 48, height: 48)
                    .background(PPFamily.people.gradient)
                    .clipShape(RoundedRectangle(cornerRadius: 48 * 0.29, style: .continuous))
                VStack(alignment: .leading, spacing: 4) {
                    Text(wholesaler.name)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    HStack(spacing: 8) {
                        if let trade = wholesaler.trade?.trimmingCharacters(in: .whitespacesAndNewlines), !trade.isEmpty {
                            Text(trade)
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundStyle(Color(red: 0.706, green: 0.325, blue: 0.035))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 3)
                                .background(WholesalersTheme.chipAmberBg)
                                .clipShape(Capsule())
                        }
                        if let city = wholesaler.cityFromAddress {
                            Label(city, systemImage: "mappin.and.ellipse")
                                .font(.system(size: 11.5))
                                .foregroundStyle(WholesalersTheme.inkMut)
                        }
                        Text("\(wholesaler.contacts.count) contact\(wholesaler.contacts.count == 1 ? "" : "s")")
                            .font(.system(size: 11.5))
                            .foregroundStyle(WholesalersTheme.inkMut)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(16)

            if !wholesaler.contacts.isEmpty {
                VStack(spacing: 8) {
                    ForEach(wholesaler.contacts.prefix(2)) { contact in
                        HStack(spacing: 10) {
                            Text(String(contact.name.prefix(1)).uppercased())
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 30, height: 30)
                                .background(WholesalersTheme.indigo)
                                .clipShape(Circle())
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(contact.name)
                                        .font(.system(size: 13, weight: .bold))
                                    if contact.isPrimary {
                                        Text("PRIMARY")
                                            .font(.system(size: 9.5, weight: .heavy))
                                            .foregroundStyle(WholesalersTheme.green)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(WholesalersTheme.chipGreenBg)
                                            .clipShape(RoundedRectangle(cornerRadius: 5))
                                    }
                                }
                                Text(contact.email.isEmpty ? "No email" : contact.email)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(WholesalersTheme.inkMut)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.vertical, 10)
                        .padding(.horizontal, 12)
                        .background(PPColor.well)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    if wholesaler.contacts.count > 2 {
                        Text("+\(wholesaler.contacts.count - 2) more contacts")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(PPColor.brand)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }
}

// MARK: - Detail

struct WholesalerDetailView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var userStore: UserStore
    let wholesaler: Wholesaler
    let sendRecords: [MaterialSendRecord]
    var onUpdated: () -> Void

    @State private var showingEdit = false
    @State private var showingSendHistory = false
    @State private var jobProjects: [Project] = []

    private var stats: (orders: Int, lastOrder: Date?) {
        WholesalerActivity.stats(for: wholesaler, records: sendRecords)
    }

    private var recentActivity: [MaterialSendRecord] {
        WholesalerActivity.recent(for: wholesaler, records: sendRecords, limit: 5)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                heroCard
                VStack(alignment: .leading, spacing: 14) {
                    quickActions
                    contactsSection
                    detailsSection
                    if !recentActivity.isEmpty {
                        activitySection
                    }
                }
                .padding(.top, 18)
                .padding(.bottom, 24)
                .ppContentSheet()
            }
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle("Wholesaler")
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showingEdit = true } label: {
                    Image(systemName: "square.and.pencil")
                }
                .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
                .accessibilityLabel("Edit wholesaler")
                .accessibilityIdentifier("wholesalerDetail.edit")
            }
        }
        .sheet(isPresented: $showingEdit) {
            WholesalerEditorSheet(mode: .edit(wholesaler), wholesaler: wholesaler, isPresented: $showingEdit, onSaved: onUpdated)
                .environmentObject(firebaseBackend)
        }
        .sheet(isPresented: $showingSendHistory) {
            WholesalerSendHistoryView(
                wholesaler: wholesaler,
                records: sendRecords,
                projects: jobProjects
            )
            .environmentObject(userStore)
        }
        .task { await loadJobProjects() }
    }

    private func loadJobProjects() async {
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        do {
            let projects = try await firebaseBackend.loadProjects(organizationId: organizationId)
            let smallWorks = try await firebaseBackend.loadSmallWorks(organizationId: organizationId)
            await MainActor.run { jobProjects = projects + smallWorks }
        } catch {
            logAndReportError("Error loading jobs for wholesaler history: \(error.localizedDescription)")
        }
    }

    /// Home-style navy header. Same name, subtitle and stats the old hero card showed.
    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .center, spacing: 13) {
                Text(WholesalerFormatting.monogram(for: wholesaler.name))
                    .font(.system(size: 20, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 54, height: 54)
                    .background(PPFamily.people.gradient)
                    .clipShape(RoundedRectangle(cornerRadius: 54 * 0.29, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 54 * 0.29, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                    )
                PPNavyPageTitle(title: wholesaler.name, subtitle: subtitleLine)
            }
            HStack(alignment: .top, spacing: 12) {
                statTile(value: "\(stats.orders)", label: "Total orders")
                PPStatDivider()
                statTile(value: "\(wholesaler.contacts.count)", label: "Contacts")
                PPStatDivider()
                statTile(value: WholesalerActivity.relativeLastOrder(stats.lastOrder), label: "Last order")
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 12)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    private var subtitleLine: String {
        var parts: [String] = []
        if let trade = wholesaler.trade?.trimmingCharacters(in: .whitespacesAndNewlines), !trade.isEmpty {
            parts.append(trade)
        }
        if let city = wholesaler.cityFromAddress { parts.append(city) }
        return parts.isEmpty ? "Wholesaler" : parts.joined(separator: " · ")
    }

    /// PPStat look, with the value kept to one line (the last-order text can be long).
    private func statTile(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(value)
                .font(.system(.title2, design: .rounded))
                .fontWeight(.bold)
                .monospacedDigit()
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.55)
            Text(label)
                .font(.caption)
                .foregroundStyle(PPColor.onNavyCaption)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private var quickActions: some View {
        if userStore.canViewWholesalerOrderHistory() {
            PPGroupedCard {
                Button { showingSendHistory = true } label: {
                    PPMenuRowLabel(
                        title: "Quote & order history",
                        symbol: "clock.arrow.circlepath",
                        family: .trade,
                        subtitle: "Search sends across all projects and small works"
                    )
                }
                .accessibilityIdentifier("wholesalerDetail.clockArrowCirclepath")
                .buttonStyle(PPMenuRowButtonStyle())
            }
            .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        }
    }

    private func quickTile(title: String, icon: String, bg: Color, fg: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(fg)
                    .frame(width: 34, height: 34)
                    .background(bg)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                Text(title)
                    .font(.system(size: 11.5, weight: .bold))
                    .foregroundStyle(WholesalersTheme.ink)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(WholesalersTheme.card)
            .clipShape(RoundedRectangle(cornerRadius: 13))
            .shadow(color: .black.opacity(0.04), radius: 6, y: 2)
        }
        .accessibilityIdentifier("wholesalerDetail.\(AccessibilityID.token(title))")
        .buttonStyle(.plain)
    }

    private var contactsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("CONTACTS · \(wholesaler.contacts.count)")
                .font(.footnote.weight(.semibold))
                .tracking(0.8)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                if wholesaler.contacts.isEmpty {
                    Text("Add your first contact in Edit.")
                        .font(.system(size: 13))
                        .foregroundStyle(WholesalersTheme.inkMut)
                        .padding(16)
                } else {
                    ForEach(Array(wholesaler.contacts.enumerated()), id: \.element.id) { index, contact in
                        HStack(spacing: 12) {
                            contactAvatar(contact, index: index)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(contact.name)
                                        .font(.system(size: 13.5, weight: .bold))
                                    if contact.isPrimary {
                                        Text("PRIMARY")
                                            .font(.system(size: 9.5, weight: .heavy))
                                            .foregroundStyle(WholesalersTheme.green)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(WholesalersTheme.chipGreenBg)
                                            .clipShape(RoundedRectangle(cornerRadius: 5))
                                    }
                                }
                                Text(contact.email.isEmpty ? "No email" : contact.email)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(WholesalersTheme.inkMut)
                            }
                            Spacer(minLength: 0)
                            Button {
                                openMail(contact: contact)
                            } label: {
                                Image(systemName: "envelope.fill")
                                    .foregroundStyle(PPColor.brand)
                                    .frame(width: 32, height: 32)
                                    .background(PPColor.brand.opacity(0.12))
                                    .clipShape(Circle())
                            }
                            .accessibilityLabel("Email \(contact.name)")
                            .accessibilityIdentifier("wholesalerDetail.row.\(contact.id).envelopeFill")
                            .disabled(contact.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .padding(.vertical, 13)
                        .padding(.horizontal, 16)
                        if contact.id != wholesaler.contacts.last?.id {
                            Divider().padding(.leading, 66)
                        }
                    }
                }
            }
            .background(PPColor.card)
            .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        }
    }

    private var detailsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("DETAILS")
                .font(.footnote.weight(.semibold))
                .tracking(0.8)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                if let address = wholesaler.address?.trimmingCharacters(in: .whitespacesAndNewlines), !address.isEmpty {
                    detailRow(icon: "mappin.and.ellipse", tint: WholesalersTheme.chipBlueBg, title: "Address", value: UKPostcodeText.tidyAddress(address))
                }
                if let account = wholesaler.accountNumber?.trimmingCharacters(in: .whitespacesAndNewlines), !account.isEmpty {
                    HStack(alignment: .top, spacing: 12) {
                        PPIconTile(symbol: "archivebox.fill", family: .system, size: PPMetrics.menuIcon)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("ACCOUNT NUMBER")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Text(account)
                                .font(.body.weight(.semibold))
                        }
                        Spacer(minLength: 0)
                        Button {
                            UIPasteboard.general.string = account
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .foregroundStyle(WholesalersTheme.inkMut)
                        }
                            .accessibilityLabel("Copy account number")
                            .accessibilityIdentifier("wholesalerDetail.docOnDoc")
                    }
                    .padding(.vertical, 13)
                    .padding(.horizontal, 16)
                }
            }
            .background(PPColor.card)
            .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        }
    }

    private var activitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("RECENT ACTIVITY")
                .font(.footnote.weight(.semibold))
                .tracking(0.8)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                ForEach(recentActivity) { record in
                    HStack(spacing: 12) {
                        PPIconTile(
                            symbol: record.requestType == .quote ? "doc.text.fill" : "paperplane.fill",
                            family: record.requestType == .quote ? .sites : .plan,
                            size: PPMetrics.menuIcon
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(record.requestTypeLabel) · \(record.itemCountLabel)")
                                .font(.system(size: 13, weight: .bold))
                            Text(record.lines.prefix(2).map(\.name).joined(separator: ", "))
                                .font(.system(size: 11.5))
                                .foregroundStyle(WholesalersTheme.inkMut)
                                .lineLimit(1)
                            if let required = record.requiredDeliverySummary {
                                Text(required)
                                    .font(.system(size: 11))
                                    .foregroundStyle(WholesalersTheme.inkMut)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 0)
                        Text(record.sentAt.formatted(.relative(presentation: .named)))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(WholesalersTheme.inkMut)
                    }
                    .padding(.vertical, 13)
                    .padding(.horizontal, 16)
                    if record.id != recentActivity.last?.id {
                        Divider().padding(.leading, 58)
                    }
                }
            }
            .background(PPColor.card)
            .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        }
    }

    @ViewBuilder
    private func detailRow(icon: String, tint: Color, title: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            PPIconTile(symbol: icon, family: .sites, size: PPMetrics.menuIcon)
            VStack(alignment: .leading, spacing: 2) {
                Text(title.uppercased())
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 13)
        .padding(.horizontal, 16)
    }

    private func contactAvatar(_ contact: WholesalerContact, index: Int) -> some View {
        let colors: [Color] = [WholesalersTheme.indigo, WholesalersTheme.green, PPColor.brand, Color(red: 0.706, green: 0.325, blue: 0.035)]
        return Text(String(contact.name.prefix(1)).uppercased())
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 38, height: 38)
            .background(colors[index % colors.count])
            .clipShape(Circle())
    }

    private func openMail(contact: WholesalerContact) {
        let email = contact.email.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty, let url = URL(string: "mailto:\(email)") else { return }
        UIApplication.shared.open(url)
    }
}

// MARK: - Organisation quote/order history (wholesaler profile)

private enum WholesalerHistoryTab: String, CaseIterable {
    case quotes = "Quotes"
    case orders = "Orders"
}

struct WholesalerSendHistoryView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var userStore: UserStore

    let wholesaler: Wholesaler
    let records: [MaterialSendRecord]
    let projects: [Project]

    @State private var selectedTab: WholesalerHistoryTab = .quotes
    @State private var jobFilter: String = "All jobs"
    @State private var orderedByFilter: String = "Anyone"
    @State private var dateFilter: Date = Date()
    @State private var useDateFilter = false
    @State private var materialSearch = ""
    @State private var expandedRecordIds: Set<UUID> = []

    private var wholesalerRecords: [MaterialSendRecord] {
        records.filter { $0.involves(wholesaler: wholesaler) }
    }

    private var jobOptions: [String] {
        let labels = projects.map { jobLabel(for: $0) }.sorted()
        return ["All jobs"] + labels
    }

    private var orderedByOptions: [String] {
        var names = Set(wholesalerRecords.map(\.sentBy))
        for user in userStore.organizationUsers where canPlaceMaterialOrders(user) {
            let label = user.fullName.trimmingCharacters(in: .whitespacesAndNewlines)
            if label.isEmpty {
                names.insert(user.email)
            } else {
                names.insert(label)
            }
        }
        return ["Anyone"] + names.sorted()
    }

    /// RULEBOOK §16 `canSendMaterialOrders`: admins and super admins outside operative mode, and managers.
    private func canPlaceMaterialOrders(_ user: AppUser) -> Bool {
        guard user.isActive else { return false }
        return CanonicalBusinessEngine.canSendMaterialOrders(UserStore.staffAccountRole(for: user))
    }

    private var filteredRecords: [MaterialSendRecord] {
        let pickedDayKey = OrganizationRulebookContext.dayKey(dateFilter)
        return wholesalerRecords
            .filter { record in
                switch selectedTab {
                case .quotes: return record.requestType == .quote
                case .orders: return record.requestType == .order
                }
            }
            .filter { record in
                guard jobFilter != "All jobs" else { return true }
                return jobLabel(for: record.projectId) == jobFilter
            }
            .filter { record in
                guard orderedByFilter != "Anyone" else { return true }
                return record.sentBy == orderedByFilter
            }
            .filter { record in
                guard useDateFilter else { return true }
                return CanonicalBusinessEngine.wholesalerSendIsOnDay(
                    requestType: record.requestType.rawValue,
                    sentAt: record.sentAt,
                    materialsDate: record.materialsDate,
                    dayKey: pickedDayKey
                )
            }
            .filter { record in
                let q = materialSearch.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !q.isEmpty else { return true }
                let hits = CanonicalBusinessEngine.rankMaterialRecords(
                    query: q,
                    records: record.lines.map { line in
                        CanonicalBusinessEngine.CanonicalMaterialRecord(
                            name: line.name,
                            brand: CanonicalBusinessEngine.materialBrandStored(line.brand),
                            productCode: line.productCode ?? "",
                            length: line.lengthDisplay ?? ""
                        )
                    }
                )
                return !(hits ?? []).isEmpty
            }
            .sorted { $0.sentAt > $1.sentAt }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Type", selection: $selectedTab) {
                    ForEach(WholesalerHistoryTab.allCases, id: \.self) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .accessibilityIdentifier("wholesalerSendHistory.type")
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                filtersPanel

                ScrollView {
                    LazyVStack(spacing: 10) {
                        if filteredRecords.isEmpty {
                            Text("No \(selectedTab.rawValue.lowercased()) match your filters")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.top, 40)
                        } else {
                            ForEach(filteredRecords) { record in
                                wholesalerHistoryCard(record)
                            }
                        }
                    }
                    .padding(16)
                }
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("\(wholesaler.name) history")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("wholesalerSendHistory.close")
                }
            }
        }
        .task {
            if userStore.organizationUsers.isEmpty {
                await userStore.loadOrganizationUsers()
            }
        }
    }

    private var filtersPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Filters")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if useDateFilter || jobFilter != "All jobs" || orderedByFilter != "Anyone" || !materialSearch.isEmpty {
                    Button("Clear") {
                        jobFilter = "All jobs"
                        orderedByFilter = "Anyone"
                        useDateFilter = false
                        materialSearch = ""
                    }
                    .accessibilityIdentifier("wholesalerSendHistory.clear")
                    .font(.system(size: 12, weight: .semibold))
                }
            }
            HStack(spacing: 8) {
                Menu {
                    ForEach(jobOptions, id: \.self) { job in
                        Button(job) { jobFilter = job }
                            .accessibilityIdentifier("wholesalerSendHistory.row.\(job).\(AccessibilityID.token(job))")
                    }
                } label: {
                    filterChip(title: "Job", value: jobFilter)
                }
                    .accessibilityIdentifier("wholesalerSendHistory.job")
                Menu {
                    ForEach(orderedByOptions, id: \.self) { name in
                        Button(name) { orderedByFilter = name }
                            .accessibilityIdentifier("wholesalerSendHistory.row.\(name).\(AccessibilityID.token(name))")
                    }
                } label: {
                    filterChip(title: "Ordered by", value: orderedByFilter)
                }
                    .accessibilityIdentifier("wholesalerSendHistory.orderedBy")
            }
            HStack(spacing: 8) {
                Toggle("Filter by materials day", isOn: $useDateFilter)
                    .accessibilityIdentifier("wholesalerSendHistory.filterByMaterialsDay")
                    .font(.system(size: 12, weight: .medium))
                if useDateFilter {
                    DatePicker("", selection: $dateFilter, displayedComponents: .date)
                        .closesCalendarOnDayPick(dateFilter)
                        .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                        .accessibilityIdentifier("wholesalerSendHistory.datePicker")
                        .labelsHidden()
                }
            }
            TextField("Search materials (name, brand, code)", text: $materialSearch)
                .accessibilityIdentifier("wholesalerSendHistory.searchMaterialsNameBrandCode")
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 14))
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func filterChip(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title.uppercased())
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(WholesalersTheme.inkMut)
            Text(value)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private func wholesalerHistoryCard(_ record: MaterialSendRecord) -> some View {
        let isExpanded = expandedRecordIds.contains(record.id)
        let isQuote = record.requestType == .quote
        VStack(alignment: .leading, spacing: 0) {
            Button {
                if isExpanded { expandedRecordIds.remove(record.id) }
                else { expandedRecordIds.insert(record.id) }
            } label: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(isQuote ? "QUOTE" : "ORDER")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(isQuote ? WholesalersTheme.green : PPColor.brand)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(isQuote ? WholesalersTheme.chipGreenBg : WholesalersTheme.chipBlueBg)
                            .clipShape(Capsule())
                        Spacer()
                        Text(record.sentAt.organizationText(date: .abbreviated, time: .shortened))
                            .font(.system(size: 11))
                            .foregroundStyle(WholesalersTheme.inkMut)
                    }
                    if let job = jobLabel(for: record.projectId) {
                        Text(job)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(WholesalersTheme.ink)
                    }
                    Text("Materials day: \(record.historyDay().formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: OrganizationRulebookContext.timeZone))) · by \(record.sentBy)")
                        .font(.system(size: 12))
                        .foregroundStyle(WholesalersTheme.inkMut)
                    if let required = record.requiredDeliverySummary {
                        Text(required)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(WholesalersTheme.ink)
                    }
                    if !isExpanded, !record.lines.isEmpty {
                        Text(record.lines.map(\.name).joined(separator: " · "))
                            .font(.system(size: 12))
                            .foregroundStyle(WholesalersTheme.inkSoft)
                            .lineLimit(2)
                    }
                }
                .padding(14)
            }
            .accessibilityIdentifier("wholesalerSendHistory.quote")
            .buttonStyle(.plain)
            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(record.lines, id: \.materialId) { line in
                        Text("· \(line.name) — \(line.historyText)")
                            .font(.system(size: 12))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
        }
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
    }

    private func jobLabel(for project: Project) -> String {
        "\(project.jobNumber) · \(project.siteName)"
    }

    private func jobLabel(for projectId: UUID) -> String? {
        guard let p = projects.first(where: { $0.id == projectId }) else { return nil }
        return jobLabel(for: p)
    }
}

enum WholesalerActivity {
    static func stats(for wholesaler: Wholesaler, records: [MaterialSendRecord]) -> (orders: Int, lastOrder: Date?) {
        let matching = records.filter { $0.involves(wholesaler: wholesaler) && $0.requestType == .order }
        let last = matching.map(\.sentAt).max()
        return (matching.count, last)
    }

    static func recent(for wholesaler: Wholesaler, records: [MaterialSendRecord], limit: Int) -> [MaterialSendRecord] {
        records
            .filter { $0.involves(wholesaler: wholesaler) }
            .sorted { $0.sentAt > $1.sentAt }
            .prefix(limit)
            .map { $0 }
    }

    static func relativeLastOrder(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(.relative(presentation: .named))
    }
}

// MARK: - Editor (add / edit)

enum WholesalerEditorMode {
    case create
    case edit(Wholesaler)
}

struct WholesalerEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend

    let mode: WholesalerEditorMode
    let wholesaler: Wholesaler?
    @Binding var isPresented: Bool
    var onSaved: () -> Void

    /// The wholesaler as this sheet opened it: `wholesaler` follows the live list while the sheet is open.
    @State private var opened: Wholesaler?
    @State private var name = ""
    @State private var trade = ""
    @State private var address = ""
    @State private var accountNumber = ""
    @State private var contacts: [WholesalerContact] = []
    @State private var isSaving = false
    /// Why the save or the delete did not go through; what was typed stays.
    @State private var saveRefusal: String?
    @State private var deleteRefusal: String?
    @State private var showingDeleteConfirmation = false

    private var isEdit: Bool {
        if case .edit = mode { return true }
        return false
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    sectionHeader("WHOLESALER DETAILS")
                    VStack(spacing: 0) {
                        editorField(icon: "building.2.fill", tint: WholesalersTheme.chipIndigoBg, label: "Name", text: $name, required: true)
                        editorField(icon: "star.fill", tint: WholesalersTheme.chipAmberBg, label: "Trade / category", text: $trade, required: false)
                        editorField(icon: "mappin.and.ellipse", tint: WholesalersTheme.chipBlueBg, label: "Address · optional", text: $address, required: false)
                        editorField(icon: "archivebox.fill", tint: WholesalersTheme.chipGreenBg, label: "Account number · optional", text: $accountNumber, required: false)
                    }
                    .background(PPColor.card)
                    .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))

                    sectionHeader("STAFF / CONTACTS · \(contacts.count)")
                    VStack(spacing: 8) {
                        if contacts.isEmpty {
                            Text("Add at least one contact with name and email.")
                                .font(.system(size: 13))
                                .foregroundStyle(WholesalersTheme.inkMut)
                                .padding(12)
                        }
                        ForEach(Array(contacts.enumerated()), id: \.element.id) { index, contact in
                            contactEditRow(contact, index: index)
                        }
                        Button { addContact() } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "plus")
                                    .frame(width: 28, height: 28)
                                    .background(WholesalersTheme.chipBlueBg)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                Text("Add contact")
                                    .font(.system(size: 14, weight: .bold))
                            }
                            .foregroundStyle(PPColor.brand)
                        }
                        .accessibilityIdentifier("wholesalerEditor.add")
                        .padding(.top, 4)
                    }
                    .padding(12)
                    .background(PPColor.card)
                    .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))

                    if isEdit {
                        Button(role: .destructive) { showingDeleteConfirmation = true } label: {
                            HStack {
                                Image(systemName: "trash")
                                Text("Delete Wholesaler")
                            }
                            .font(.system(size: 15, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(PPColor.card)
                            .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
                        }
                        .accessibilityIdentifier("wholesalerEditor.delete")
                        .padding(.top, 8)
                    }
                }
                .padding(16)
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle(isEdit ? "Edit Wholesaler" : "Add Wholesaler")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { isPresented = false }
                        .accessibilityIdentifier("wholesalerEditor.cancel")
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(PPColor.onNavyFill)
                        .clipShape(Capsule())
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }
                        .accessibilityIdentifier("wholesalerEditor.save")
                        .fontWeight(.bold)
                        .disabled(!canSave || isSaving)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(canSave ? PPColor.brand : PPColor.onNavyFill)
                        .foregroundStyle(.white)
                        .clipShape(Capsule())
                }
            }
            .onAppear(perform: loadInitial)
            .alert("Delete Wholesaler", isPresented: $showingDeleteConfirmation) {
                Button("Cancel", role: .cancel) {}
                    .accessibilityIdentifier("wholesalerEditor.cancel2")
                Button("Delete", role: .destructive) { Task { await deleteWholesaler() } }
                    .accessibilityIdentifier("wholesalerEditor.delete2")
            } message: {
                Text("Are you sure you want to delete \(name)? This cannot be undone.")
            }
            // As on Edit Client: Save is at the top of the sheet and Delete at the bottom, so a line in it could be out of sight.
            .alert("Not deleted", isPresented: Binding(get: { deleteRefusal != nil }, set: { if !$0 { deleteRefusal = nil } })) {
                Button("OK", role: .cancel) { deleteRefusal = nil }
                    .accessibilityIdentifier("wholesalerEditor.notDeletedOk")
            } message: {
                Text(deleteRefusal ?? "")
            }
            .alert("Not saved", isPresented: Binding(get: { saveRefusal != nil }, set: { if !$0 { saveRefusal = nil } })) {
                Button("OK", role: .cancel) { saveRefusal = nil }
                    .accessibilityIdentifier("wholesalerEditor.notSavedOk")
            } message: {
                Text(saveRefusal ?? "")
            }
        }
    }

    private var canSave: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && contacts.contains { !$0.name.isEmpty && !$0.email.isEmpty }
    }

    private func loadInitial() {
        if case .edit(let w) = mode {
            opened = w
            name = w.name
            trade = w.trade ?? ""
            address = w.address ?? ""
            accountNumber = w.accountNumber ?? ""
            contacts = w.contacts
        } else if contacts.isEmpty {
            contacts = [WholesalerContact(name: "", email: "", isPrimary: true)]
        }
    }

    @ViewBuilder
    private func contactEditRow(_ contact: WholesalerContact, index: Int) -> some View {
        let nameBinding = Binding(
            get: { contacts.indices.contains(index) ? contacts[index].name : "" },
            set: { if contacts.indices.contains(index) { contacts[index].name = $0 } }
        )
        let emailBinding = Binding(
            get: { contacts.indices.contains(index) ? contacts[index].email : "" },
            set: { if contacts.indices.contains(index) { contacts[index].email = $0 } }
        )
        let phoneBinding = Binding(
            get: { contacts.indices.contains(index) ? (contacts[index].phone ?? "") : "" },
            set: { if contacts.indices.contains(index) { contacts[index].phone = $0 } }
        )
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Text(String((contacts.indices.contains(index) ? contacts[index].name : "?").prefix(1)).uppercased())
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(WholesalersTheme.indigo)
                    .clipShape(Circle())
                VStack(alignment: .leading, spacing: 6) {
                    TextField("Name", text: nameBinding)
                        .accessibilityIdentifier("wholesalerEditor.name")
                        .font(.system(size: 14, weight: .bold))
                    TextField("Email", text: emailBinding)
                        .accessibilityIdentifier("wholesalerEditor.email")
                        .font(.system(size: 12))
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                    TextField("Mobile · WhatsApp (optional)", text: phoneBinding)
                        .accessibilityIdentifier("wholesalerEditor.mobile")
                        .font(.system(size: 12))
                        .keyboardType(.phonePad)
                    if contact.isPrimary {
                        Text("PRIMARY · order & quote emails go here")
                            .font(.system(size: 9.5, weight: .heavy))
                            .foregroundStyle(WholesalersTheme.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(WholesalersTheme.chipGreenBg)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                    } else {
                        Button("Make primary") {
                            setPrimary(contactId: contact.id)
                        }
                        .accessibilityIdentifier("wholesalerEditor.makePrimary")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(PPColor.brand)
                    }
                }
                Menu {
                    if contacts.count > 1 {
                        Button(role: .destructive) {
                            contacts.removeAll { $0.id == contact.id }
                            ensurePrimary()
                        } label: { Label("Remove", systemImage: "trash") }
                            .accessibilityIdentifier("wholesalerEditor.remove2")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 30, height: 30)
                }
                    .accessibilityLabel("Contact options")
                    .accessibilityIdentifier("wholesalerEditor.remove")
            }
        }
        .padding(12)
        .background(PPColor.well)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func setPrimary(contactId: UUID) {
        for i in contacts.indices {
            contacts[i].isPrimary = contacts[i].id == contactId
        }
    }

    private func ensurePrimary() {
        guard !contacts.isEmpty else { return }
        if !contacts.contains(where: \.isPrimary) {
            contacts[0].isPrimary = true
        }
    }

    private func addContact() {
        contacts.append(WholesalerContact(name: "", email: "", isPrimary: contacts.isEmpty))
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text)
            .font(.footnote.weight(.semibold))
            .tracking(0.8)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }

    @ViewBuilder
    private func editorField(icon: String, tint: Color, label: String, text: Binding<String>, required: Bool) -> some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: icon)
                .foregroundStyle(WholesalersTheme.inkSoft)
                .frame(width: 30, height: 30)
                .background(tint)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 4) {
                Text(label.uppercased())
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(WholesalersTheme.inkMut)
                TextField(required ? "Required" : "Optional", text: text)
                    .accessibilityIdentifier("wholesalerEditor.required")
                    .font(.system(size: 14.5, weight: .semibold))
            }
            .padding(.vertical, 13)
        }
        .padding(.horizontal, 16)
        .overlay(Divider(), alignment: .bottom)
    }

    static let notDeletedMessage = "Could not delete this wholesaler. Try again."

    /// The words of a save that failed: the rulebook's own (deleted on another device, no name), else the website's.
    static func saveRefusal(_ error: Error?) -> String {
        if let error, error is RecordDeletedElsewhereError || (error as NSError).domain == "WholesalerNotSaved" {
            return error.localizedDescription
        }
        return "Could not save this wholesaler. Try again."
    }

    private func save() async {
        guard canSave else { return }
        isSaving = true
        saveRefusal = nil
        ensurePrimary()
        let trimmedContacts = contacts.filter {
            !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let primaryId = trimmedContacts.first(where: \.isPrimary)?.id ?? trimmedContacts.first?.id
        var item = wholesaler ?? Wholesaler(
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            primaryContactId: primaryId,
            contacts: trimmedContacts
        )
        item.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let tradeTrimmed = trade.trimmingCharacters(in: .whitespacesAndNewlines)
        item.trade = tradeTrimmed.isEmpty ? nil : tradeTrimmed
        let addressTrimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        item.address = addressTrimmed.isEmpty ? nil : addressTrimmed
        let accountTrimmed = accountNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        item.accountNumber = accountTrimmed.isEmpty ? nil : accountTrimmed
        // RULEBOOK 1.156.0 §28 `wholesalerFields` drops a half-filled contact, except one already stored that way.
        item.contacts = contacts
        item.primaryContactId = primaryId
        item.updatedAt = Date()

        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            await MainActor.run {
                isSaving = false
                saveRefusal = Self.saveRefusal(nil)
                Feedback.saved(false)
            }
            return
        }
        do {
            try await firebaseBackend.saveWholesaler(item, opened: opened, organizationId: organizationId)
            await MainActor.run {
                isSaving = false
                isPresented = false
                onSaved()
                NotificationCenter.default.post(name: NSNotification.Name("reloadWholesalers"), object: nil)
                Feedback.saved(true)
            }
        } catch {
            await MainActor.run {
                isSaving = false
                saveRefusal = Self.saveRefusal(error)
                Feedback.saved(false)
            }
        }
    }

    private func deleteWholesaler() async {
        guard case .edit(let w) = mode else { return }
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            deleteRefusal = Self.notDeletedMessage
            Feedback.saved(false)
            return
        }
        do {
            try await firebaseBackend.deleteWholesaler(wholesalerId: w.id, organizationId: organizationId)
            await MainActor.run {
                isPresented = false
                onSaved()
                NotificationCenter.default.post(name: NSNotification.Name("reloadWholesalers"), object: nil)
                Feedback.saved(true)
            }
        } catch {
            print("Delete wholesaler failed: \(error)")
            deleteRefusal = Self.notDeletedMessage
            Feedback.saved(false)
        }
    }
}
