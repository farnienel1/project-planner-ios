import SwiftUI

struct SubcontractorsView: View {
    @EnvironmentObject var subcontractorStore: SubcontractorStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @State private var showingAdd = false
    @State private var searchText = ""
    @State private var selectedTradeFilter: String?

    private var availableTradeFilters: [String] {
        CanonicalBusinessEngine.subcontractorTrades(
            subcontractorStore.subcontractors.map { $0.subcontractorType.trimmingCharacters(in: .whitespacesAndNewlines) }
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 14) {
                    summaryHero
                    searchBar
                    if !availableTradeFilters.isEmpty {
                        tradeFilterRow
                    }
                }
                .padding(.horizontal, PPMetrics.screenGutter)
                .padding(.top, 12)
                .padding(.bottom, PPMetrics.headerBottomPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
                .ppNavyHeader()

                VStack(alignment: .leading, spacing: 10) {
                    PPGroupLabel(text: "Firms")
                        .padding(.top, -6)
                    if filteredSubcontractors.isEmpty {
                        emptyState
                    } else {
                        ForEach(filteredSubcontractors) { subcontractor in
                            NavigationLink {
                                SubcontractorFirmDetailView(subcontractorId: subcontractor.id)
                                    .environmentObject(subcontractorStore)
                                    .environmentObject(firebaseBackend)
                            } label: {
                                subcontractorCard(subcontractor)
                            }
                            .accessibilityIdentifier("subcontractors.row.\(subcontractor.id)")
                            .buttonStyle(PPPressableButtonStyle())
                        }
                    }
                }
                .padding(.bottom, 28)
                .ppContentSheet()
            }
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle("Sub contractors")
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button {
                    NotificationCenter.default.post(name: NSNotification.Name("goBackToPreviousTab"), object: nil)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                        Text("Back")
                    }
                    .foregroundStyle(.white)
                    .fontWeight(.semibold)
                }
                    .accessibilityIdentifier("subcontractors.gobacktoprevioustab")
            }
            ToolbarItem(placement: .topBarTrailing) {
                if userStore.canManageSubcontractors() {
                    Button {
                        showingAdd = true
                    } label: {
                        Image(systemName: "plus")
                    }
                        .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
                        .accessibilityLabel("Add sub contractor")
                        .accessibilityIdentifier("subcontractors.add")
                }
            }
        }
        .sheet(isPresented: $showingAdd, onDismiss: {
            Task { await subcontractorStore.loadData() }
        }) {
            SubcontractorFirmEditorView(existingSubcontractor: nil)
                .environmentObject(subcontractorStore)
                .environmentObject(firebaseBackend)
        }
        .task(id: firebaseBackend.currentOrganization?.firestoreDocumentId ?? "") {
            guard !(firebaseBackend.currentOrganization?.firestoreDocumentId ?? "").isEmpty else { return }
            await subcontractorStore.loadData()
            if let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId {
                let orgTrades = await firebaseBackend.loadOrganizationTradeTypes(organizationId: orgId)
                TradeTypeInventory.register(trades: orgTrades)
            }
        }
    }

    private var filteredSubcontractors: [Subcontractor] {
        subcontractorStore.subcontractors
            .filter { sub in
                if let selectedTradeFilter,
                   sub.subcontractorType.caseInsensitiveCompare(selectedTradeFilter) != .orderedSame {
                    return false
                }
                let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !q.isEmpty else { return true }
                return sub.name.localizedCaseInsensitiveContains(q) || sub.subcontractorType.localizedCaseInsensitiveContains(q)
            }
            .sorted(by: Subcontractor.byName)
    }

    private var tradeFilterRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                tradeFilterChip(label: "All", isSelected: selectedTradeFilter == nil) {
                    selectedTradeFilter = nil
                }
                ForEach(availableTradeFilters, id: \.self) { trade in
                    tradeFilterChip(label: trade, isSelected: selectedTradeFilter == trade) {
                        selectedTradeFilter = trade
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func tradeFilterChip(label: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(isSelected ? PPColor.navy : Color.white.opacity(0.85))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Capsule().fill(isSelected ? Color.white : PPColor.onNavyFill))
                .overlay(
                    Capsule().strokeBorder(isSelected ? Color.clear : PPColor.onNavyStroke, lineWidth: 0.5)
                )
        }
        .accessibilityIdentifier("subcontractors.filter.all")
        .buttonStyle(.plain)
    }

    private var summaryHero: some View {
        let firms = subcontractorStore.subcontractors.count
        let operatives = subcontractorStore.subcontractors.reduce(0) { $0 + $1.contacts.count }
        return VStack(alignment: .leading, spacing: 14) {
            Text("YOUR SUB CONTRACTORS")
                .font(.caption2.weight(.semibold))
                .tracking(1.1)
                .foregroundStyle(PPColor.onNavySecondary)
            HStack(alignment: .top, spacing: 12) {
                PPStat(value: "\(firms)", label: "Firm\(firms == 1 ? "" : "s")")
                PPStatDivider()
                PPStat(value: "\(operatives)", label: "Operative\(operatives == 1 ? "" : "s")")
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(PPColor.onNavySecondary)
            TextField("Search firms or trades…", text: $searchText)
                .accessibilityIdentifier("subcontractors.searchFirmsOrTrades")
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .foregroundStyle(.white)
        .background(PPColor.onNavyFill, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(PPColor.onNavyStroke, lineWidth: 0.5)
        )
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            PPIconTile(symbol: "person.2.badge.gearshape.fill", family: .trade, size: PPMetrics.quickActionIcon, lifted: true)
            Text(ListNotRead.title("No sub contractors yet", list: "sub contractors", notRead: subcontractorStore.listNotRead, hidden: !subcontractorStore.subcontractors.isEmpty))
                .font(.system(.title3, design: .rounded))
                .fontWeight(.semibold)
            Text(ListNotRead.message("Add your first sub contractor to start booking them to projects and small works.", notRead: subcontractorStore.listNotRead, hidden: !subcontractorStore.subcontractors.isEmpty))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 20)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private func subcontractorCard(_ subcontractor: Subcontractor) -> some View {
        let previewContacts = Array(subcontractor.contacts.prefix(3))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Text(initials(for: subcontractor.name))
                    .font(.system(size: 15, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(
                        LinearGradient(
                            colors: tradeChipColors(for: subcontractor.subcontractorType).gradient,
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        in: RoundedRectangle(cornerRadius: 44 * 0.29, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 44 * 0.29, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                    )
                VStack(alignment: .leading, spacing: 4) {
                    Text(subcontractor.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(subcontractor.subcontractorType)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(tradeChipColors(for: subcontractor.subcontractorType).foreground)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(tradeChipColors(for: subcontractor.subcontractorType).background)
                            .clipShape(Capsule())
                        Text("\(subcontractor.contacts.count) Operative\(subcontractor.contacts.count == 1 ? "" : "s")")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            if !previewContacts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(previewContacts.enumerated()), id: \.offset) { idx, contact in
                        HStack(spacing: 8) {
                            Text(initials(for: contact.name))
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 20, height: 20)
                                .background(avatarColor(index: idx))
                                .clipShape(Circle())
                            Text(contact.name)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if !contact.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(contact.email)
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    HStack(spacing: 4) {
                        Text("More")
                            .font(.caption.weight(.semibold))
                        if subcontractor.contacts.count > 3 {
                            Text("(+\(subcontractor.contacts.count - 3))")
                                .font(.caption.weight(.semibold))
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(PPColor.brand)
                }
                .padding(.leading, 56)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
    }

    private func avatarColor(index: Int) -> Color {
        switch index % 4 {
        case 0: return Color(red: 0.09, green: 0.37, blue: 0.65)
        case 1: return Color(red: 0.06, green: 0.43, blue: 0.34)
        case 2: return Color(red: 0.60, green: 0.21, blue: 0.34)
        default: return Color(red: 0.33, green: 0.29, blue: 0.72)
        }
    }

    private func initials(for name: String) -> String {
        let parts = name.split(separator: " ").prefix(2)
        let result = parts.compactMap { $0.first }.map { String($0) }.joined()
        return result.isEmpty ? "SC" : result
    }

    private func tradeChipColors(for trade: String) -> (foreground: Color, background: Color, gradient: [Color]) {
        let key = trade.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch key {
        case "electrical", "electrician":
            return (
                Color(red: 0.09, green: 0.37, blue: 0.65),
                Color(red: 0.90, green: 0.94, blue: 0.99),
                [Color(red: 0.09, green: 0.37, blue: 0.65), Color(red: 0.15, green: 0.55, blue: 0.92)]
            )
        case "plumbing", "plumbing & hvac", "hvac":
            return (
                Color(red: 0.06, green: 0.43, blue: 0.34),
                Color(red: 0.88, green: 0.97, blue: 0.93),
                [Color(red: 0.06, green: 0.43, blue: 0.34), Color(red: 0.12, green: 0.62, blue: 0.48)]
            )
        case "carpentry", "carpenter":
            return (
                Color(red: 0.55, green: 0.32, blue: 0.08),
                Color(red: 0.99, green: 0.93, blue: 0.85),
                [Color(red: 0.71, green: 0.33, blue: 0.04), Color(red: 0.85, green: 0.47, blue: 0.10)]
            )
        case "drylining", "dryliner":
            return (
                Color(red: 0.45, green: 0.28, blue: 0.58),
                Color(red: 0.95, green: 0.91, blue: 0.98),
                [Color(red: 0.45, green: 0.28, blue: 0.58), Color(red: 0.58, green: 0.38, blue: 0.72)]
            )
        case "bricklaying", "bricklayer":
            return (
                Color(red: 0.60, green: 0.21, blue: 0.34),
                Color(red: 0.99, green: 0.91, blue: 0.94),
                [Color(red: 0.60, green: 0.21, blue: 0.34), Color(red: 0.78, green: 0.30, blue: 0.42)]
            )
        case "mechanical", "ac engineer", "ventilation":
            return (
                Color(red: 0.05, green: 0.52, blue: 0.55),
                Color(red: 0.88, green: 0.97, blue: 0.98),
                [Color(red: 0.05, green: 0.52, blue: 0.55), Color(red: 0.10, green: 0.68, blue: 0.72)]
            )
        default:
            let palette: [(Color, Color, [Color])] = [
                (Color(red: 0.33, green: 0.29, blue: 0.72), Color(red: 0.92, green: 0.91, blue: 0.98), [Color(red: 0.33, green: 0.29, blue: 0.72), Color(red: 0.50, green: 0.47, blue: 0.87)]),
                (Color(red: 0.09, green: 0.37, blue: 0.65), Color(red: 0.90, green: 0.94, blue: 0.99), [Color(red: 0.09, green: 0.37, blue: 0.65), Color(red: 0.20, green: 0.50, blue: 0.80)]),
                (Color(red: 0.55, green: 0.32, blue: 0.08), Color(red: 0.99, green: 0.93, blue: 0.85), [Color(red: 0.71, green: 0.33, blue: 0.04), Color(red: 0.85, green: 0.47, blue: 0.10)])
            ]
            // Avoid `abs(hashValue)` — abs(Int.min) traps and crashes the app.
            let idx = ((key.hashValue % palette.count) + palette.count) % palette.count
            let pick = palette[idx]
            return (pick.0, pick.1, pick.2)
        }
    }
}

private struct SubcontractorFirmDetailView: View {
    @EnvironmentObject var subcontractorStore: SubcontractorStore
    let subcontractorId: UUID
    @State private var showingEdit = false
    @State private var showingAddOperative = false
    @State private var editingContact: SubcontractorContact?
    /// A failed operative save, shown so it is never silent (owner 25 Nov save sweep).
    @State private var saveError: String?

    private var subcontractor: Subcontractor? {
        subcontractorStore.subcontractors.first(where: { $0.id == subcontractorId })
    }

    var body: some View {
        ScrollView {
            if let subcontractor {
                VStack(alignment: .leading, spacing: 0) {
                    headerCard(subcontractor)

                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .firstTextBaseline) {
                            sectionLabel("Operatives · \(subcontractor.contacts.count)")
                            Spacer()
                            Button {
                                showingAddOperative = true
                            } label: {
                                Label("Add", systemImage: "plus")
                                    .font(.subheadline.weight(.semibold))
                            }
                                .tint(PPColor.brand)
                                .accessibilityIdentifier("subcontractorFirmDetail.add")
                        }
                        .padding(.top, 8)

                        operativesCard(subcontractor)

                        sectionLabel("Firm contact")
                            .padding(.top, 12)
                        contactCard(subcontractor)

                        // RULEBOOK 1.80.0 §30: insurance and RAMS documents (staff only, like this screen).
                        SubcontractorDocumentsSection(subcontractor: subcontractor)
                    }
                    .padding(.bottom, 28)
                    .ppContentSheet()
                }
            } else {
                ContentUnavailableView("Firm not found", systemImage: "exclamationmark.triangle")
                    .padding(.top, 80)
            }
        }
        .background(PPColor.page.ignoresSafeArea())
        .navigationTitle("Firm details")
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if subcontractor != nil {
                    Button {
                        showingEdit = true
                    } label: {
                        Image(systemName: "pencil")
                    }
                        .buttonStyle(PPOnNavyCircleButtonStyle(size: 36))
                        .accessibilityLabel("Edit sub contractor")
                        .accessibilityIdentifier("subcontractorFirmDetail.edit")
                }
            }
        }
        .sheet(isPresented: $showingEdit) {
            if let subcontractor {
                SubcontractorFirmEditorView(existingSubcontractor: subcontractor)
                    .environmentObject(subcontractorStore)
            } else {
                ProgressView("Loading…")
                    .padding()
            }
        }
        .alert("Not saved", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK", role: .cancel) { saveError = nil }
        } message: {
            Text(saveError ?? "")
        }
        .sheet(isPresented: $showingAddOperative) {
            if let subcontractor {
                SubcontractorOperativeEditorSheet(firmName: subcontractor.name) { newContact in
                    appendOperative(newContact)
                }
            } else {
                ProgressView("Loading…")
                    .padding()
            }
        }
        .sheet(item: $editingContact) { contact in
            if let subcontractor {
                SubcontractorOperativeEditorSheet(
                    firmName: subcontractor.name,
                    existingContact: contact
                ) { updatedContact in
                    upsertOperative(updatedContact)
                }
            } else {
                ProgressView("Loading…")
                    .padding()
            }
        }
    }

    private func appendOperative(_ contact: SubcontractorContact) {
        guard var subcontractor else { return }
        let opened = subcontractor
        subcontractor.contacts.append(contact)
        subcontractor.updatedAt = Date()
        save(subcontractor, opened: opened, person: contact)
    }

    private func upsertOperative(_ contact: SubcontractorContact) {
        guard var subcontractor else { return }
        let opened = subcontractor
        if let idx = subcontractor.contacts.firstIndex(where: { $0.id == contact.id }) {
            subcontractor.contacts[idx] = contact
        } else {
            subcontractor.contacts.append(contact)
        }
        subcontractor.updatedAt = Date()
        save(subcontractor, opened: opened, person: contact)
    }

    /// Saves the firm with the operative added or changed; the store changes its list only once saved, so a failed
    /// save would otherwise leave the person missing with no message.
    private func save(_ subcontractor: Subcontractor, opened: Subcontractor, person contact: SubcontractorContact) {
        Task {
            subcontractorStore.errorMessage = nil
            await subcontractorStore.saveSubcontractor(subcontractor, opened: opened, mode: .update)
            if let message = subcontractorStore.errorMessage, !message.isEmpty {
                saveError = "\(contact.name.isEmpty ? "This operative" : contact.name) was not saved. \(message) Try again."
                Feedback.saved(false)
            } else {
                Feedback.saved(true)
            }
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .tracking(0.8)
            .padding(.horizontal, 4)
    }

    /// Navy header (Home style): firm initials tile, name, trade and operative count pills.
    private func headerCard(_ subcontractor: Subcontractor) -> some View {
        VStack(spacing: 10) {
            Text(initials(for: subcontractor.name))
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: 64, height: 64)
                .background(PPFamily.trade.gradient, in: RoundedRectangle(cornerRadius: 64 * 0.29, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 64 * 0.29, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5)
                )
            Text(subcontractor.name)
                .font(.system(.title2, design: .rounded))
                .fontWeight(.bold)
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
            HStack(spacing: 6) {
                PPOnNavyPill(text: subcontractor.subcontractorType, symbol: "wrench.and.screwdriver.fill")
                PPOnNavyPill(text: "\(subcontractor.contacts.count) Operative\(subcontractor.contacts.count == 1 ? "" : "s")", symbol: "person.2.fill")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 16)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .ppNavyHeader()
    }

    private func operativesCard(_ subcontractor: Subcontractor) -> some View {
        VStack(spacing: 0) {
            if subcontractor.contacts.isEmpty {
                Text("No operatives added yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            } else {
                ForEach(Array(subcontractor.contacts.enumerated()), id: \.offset) { idx, contact in
                    Button {
                        editingContact = contact
                    } label: {
                        HStack(spacing: 13) {
                            Text(initials(for: contact.name))
                                .font(.system(size: 12, weight: .bold, design: .rounded))
                                .foregroundStyle(.white)
                                .frame(width: PPMetrics.menuIcon, height: PPMetrics.menuIcon)
                                .background(PPFamily.people.gradient, in: Circle())
                            VStack(alignment: .leading, spacing: 1) {
                                Text(contact.name)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                Text(contact.displayTrade)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 58)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("subcontractorFirmDetail.row.\(idx).chevronRight")
                    .buttonStyle(PPMenuRowButtonStyle())
                    if idx < subcontractor.contacts.count - 1 {
                        PPRowDivider()
                    }
                }
            }
        }
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private func contactCard(_ subcontractor: Subcontractor) -> some View {
        PPGroupedCard {
            contactRow(icon: "globe", title: "Website", value: subcontractor.website ?? "Not set", family: .plan)
            PPRowDivider()
            contactRow(icon: "location.fill", title: "Address", value: subcontractor.address.map(UKPostcodeText.tidyAddress) ?? "Not set", family: .sites)
        }
    }

    private func contactRow(icon: String, title: String, value: String, family: PPFamily) -> some View {
        PPDetailRowLabel(title: title, value: value, symbol: icon, family: family)
    }

    private func initials(for name: String) -> String {
        let parts = name.split(separator: " ").prefix(2)
        let value = parts.compactMap(\.first).map(String.init).joined()
        return value.isEmpty ? "SC" : value
    }
}

private struct SubcontractorFirmEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var subcontractorStore: SubcontractorStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    let existingSubcontractor: Subcontractor?

    @State private var name = ""
    @State private var subcontractorType = ""
    @State private var website = ""
    @State private var address = ""
    @State private var contacts: [SubcontractorContact] = []
    /// The firm as this sheet opened it: `existingSubcontractor` follows the live list while the sheet is open.
    @State private var opened: Subcontractor?
    /// One id for the whole form, so tapping Save twice writes one firm.
    @State private var newFirmId = UUID()
    @State private var showingAddOperative = false
    @State private var saveErrorMessage: String?

    private var isValid: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !subcontractorType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var knownTradeTypes: [String] {
        let extras = subcontractorStore.subcontractors.map(\.subcontractorType)
        return TradeTypeInventory.knownTrades(extra: extras)
    }

    private var tradeSuggestions: [String] {
        let query = subcontractorType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return knownTradeTypes
            .filter {
                $0.localizedCaseInsensitiveContains(query) &&
                $0.compare(query, options: .caseInsensitive) != .orderedSame
            }
            .prefix(6)
            .map { $0 }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    sectionLabel("Firm details")
                    detailsCard

                    HStack {
                        sectionLabel("Operatives")
                        Spacer()
                        Text("Names only · no logins")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }

                    operativesCard

                    Button {
                        showingAddOperative = true
                    } label: {
                        Label("Add operative", systemImage: "plus")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.theme.primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(Color(.systemGray4), style: StrokeStyle(lineWidth: 1, dash: [5]))
                            )
                    }
                    .accessibilityIdentifier("subcontractorFirmEditor.add")
                    .buttonStyle(.plain)
                }
                .padding(16)

                if let saveErrorMessage {
                    Text(saveErrorMessage)
                        .font(.caption)
                        .foregroundColor(.red)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                }
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle(existingSubcontractor == nil ? "New sub contractor" : "Edit sub contractor")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                        .tint(.white)
                        .accessibilityIdentifier("subcontractorFirmEditor.cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") { save() }
                        .accessibilityIdentifier("subcontractorFirmEditor.save")
                        .fontWeight(.semibold)
                        .tint(.white)
                        .disabled(!isValid)
                }
            }
            .sheet(isPresented: $showingAddOperative) {
                SubcontractorOperativeEditorSheet(firmName: name) { newContact in
                    contacts.append(newContact)
                }
                .environmentObject(firebaseBackend)
            }
            .onAppear {
                guard let existingSubcontractor else { return }
                opened = existingSubcontractor
                name = existingSubcontractor.name
                subcontractorType = existingSubcontractor.subcontractorType
                website = existingSubcontractor.website ?? ""
                address = existingSubcontractor.address ?? ""
                contacts = existingSubcontractor.contacts
            }
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .tracking(0.3)
    }

    private var detailsCard: some View {
        VStack(spacing: 0) {
            inputRow("Sub Contractor Name *", text: $name, placeholder: "Enter sub contractor name", autocap: .words)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                inputRow("Trade *", text: $subcontractorType, placeholder: "Enter trade type here", autocap: .words)
                if !tradeSuggestions.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(tradeSuggestions, id: \.self) { suggestion in
                                Button {
                                    subcontractorType = suggestion
                                } label: {
                                    Text(suggestion)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(Color.theme.primary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color.theme.primary.opacity(0.1))
                                        .clipShape(Capsule())
                                }
                                .accessibilityIdentifier("subcontractorFirmEditor.row.\(suggestion).\(AccessibilityID.token(suggestion))")
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.bottom, 8)
                }
            }
            Divider()
            inputRow("Website · optional", text: $website, placeholder: "Firm website", autocap: .never)
            Divider()
            inputRow("Address · optional", text: $address, placeholder: "Firm address", autocap: .words)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func inputRow(_ label: String, text: Binding<String>, placeholder: String, autocap: TextInputAutocapitalization?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            TextField(placeholder, text: text)
                .accessibilityIdentifier("subcontractorFirmEditor.\(AccessibilityID.token(placeholder))")
                .font(.system(size: 14, weight: .medium))
                .textInputAutocapitalization(autocap)
                .autocorrectionDisabled()
        }
        .padding(.vertical, 10)
    }

    private var operativesCard: some View {
        VStack(spacing: 0) {
            if contacts.isEmpty {
                Text("No operatives added yet.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            } else {
                ForEach(Array(contacts.enumerated()), id: \.element.id) { idx, contact in
                    HStack(spacing: 10) {
                        Text(initials(for: contact.name))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 26)
                            .background(Color(red: 0.09, green: 0.37, blue: 0.65))
                            .clipShape(Circle())
                        VStack(alignment: .leading, spacing: 2) {
                            Text(contact.name)
                                .font(.system(size: 12, weight: .semibold))
                            Text(contact.displayTrade)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            contacts.removeAll(where: { $0.id == contact.id })
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                            .accessibilityLabel("Remove \(contact.name)")
                            .accessibilityIdentifier("subcontractorFirmEditor.row.\(contact.id).clear")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    if idx < contacts.count - 1 {
                        Divider().padding(.leading, 12)
                    }
                }
            }
        }
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func initials(for fullName: String) -> String {
        let parts = fullName.split(separator: " ").prefix(2)
        let value = parts.compactMap(\.first).map(String.init).joined()
        return value.isEmpty ? "OP" : value
    }

    private func save() {
        let id = existingSubcontractor?.id ?? newFirmId
        let createdAt = existingSubcontractor?.createdAt ?? Date()
        let subcontractor = Subcontractor(
            id: id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            subcontractorType: subcontractorType.trimmingCharacters(in: .whitespacesAndNewlines),
            website: website.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : website.trimmingCharacters(in: .whitespacesAndNewlines),
            address: address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : address.trimmingCharacters(in: .whitespacesAndNewlines),
            contacts: contacts,
            createdAt: createdAt,
            updatedAt: Date(),
            firestoreDocumentId: existingSubcontractor?.firestoreDocumentId
        )
        Task {
            TradeTypeInventory.register(subcontractor.subcontractorType)
            // Only this save's own message counts: one left from a refused save would keep a saved firm's form open.
            subcontractorStore.errorMessage = nil
            await subcontractorStore.saveSubcontractor(subcontractor, opened: opened, mode: existingSubcontractor == nil ? .create : .update)
            if let message = subcontractorStore.errorMessage, !message.isEmpty {
                await MainActor.run {
                    saveErrorMessage = message
                    Feedback.saved(false)
                }
            } else {
                dismiss()
                Feedback.saved(true)
            }
        }
    }
}

private struct SubcontractorOperativeEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    let firmName: String
    var existingContact: SubcontractorContact? = nil
    let onSave: (SubcontractorContact) -> Void

    @State private var firstName = ""
    @State private var lastName = ""
    @State private var email = ""
    @State private var phone = ""
    @State private var position: SubcontractorContactPosition = .installer
    @State private var tradeSearchText = ""

    private var canSave: Bool {
        !firstName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !lastName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var tradeSuggestions: [String] {
        let query = tradeSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        let seeded = SubcontractorContactPosition.allCases.map(\.rawValue)
        return TradeTypeInventory.knownTrades(extra: seeded)
            .filter { $0.localizedCaseInsensitiveContains(query) }
            .prefix(8)
            .map { $0 }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    firmContextCard

                    label("Name")
                    card {
                        rowField("First name *", text: $firstName, autocap: .words)
                        Divider()
                        rowField("Last name *", text: $lastName, autocap: .words)
                    }

                    label("Contact · optional")
                    card {
                        rowField("Email", text: $email, autocap: .never)
                        Divider()
                        rowField("Phone", text: $phone, autocap: .never, keyboard: .phonePad)
                    }

                    label("Trade type")
                    card {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Image(systemName: "magnifyingglass")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Text("Search trade type suggestions")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                            rowField("Trade type", text: $tradeSearchText, autocap: .words)
                            if !tradeSuggestions.isEmpty {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 6) {
                                        ForEach(tradeSuggestions, id: \.self) { suggestion in
                                            Button {
                                                applyTradeSelection(suggestion)
                                            } label: {
                                                Text(suggestion)
                                                    .font(.system(size: 11, weight: .medium))
                                                    .foregroundStyle(Color.theme.primary)
                                                    .padding(.horizontal, 10)
                                                    .padding(.vertical, 5)
                                                    .background(Color.theme.primary.opacity(0.1))
                                                    .clipShape(Capsule())
                                            }
                                            .accessibilityIdentifier("subcontractorOperativeEditor.row.\(suggestion).\(AccessibilityID.token(suggestion))")
                                            .buttonStyle(.plain)
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 8)
                    }
                }
                .padding(16)
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle(existingContact == nil ? "Add operative" : "Edit operative")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                        .tint(.white)
                        .accessibilityIdentifier("subcontractorOperativeEditor.cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Save") {
                        saveOperative()
                    }
                    .accessibilityIdentifier("subcontractorOperativeEditor.save")
                    .fontWeight(.semibold)
                    .tint(.white)
                    .disabled(!canSave)
                }
            }
            .onAppear {
                guard let existingContact else { return }
                let parts = existingContact.name.split(separator: " ")
                firstName = parts.first.map(String.init) ?? existingContact.name
                lastName = parts.dropFirst().joined(separator: " ")
                email = existingContact.email
                phone = existingContact.contactNumber
                position = existingContact.position
                tradeSearchText = existingContact.displayTrade
            }
        }
    }

    private func applyTradeSelection(_ suggestion: String) {
        tradeSearchText = suggestion
        if let matched = SubcontractorContactPosition.allCases.first(where: {
            $0.rawValue.compare(suggestion, options: .caseInsensitive) == .orderedSame
        }) {
            position = matched
        }
    }

    private func saveOperative() {
        let typedTrade = tradeSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matchedPosition = SubcontractorContactPosition.allCases.first(where: {
            $0.rawValue.compare(typedTrade, options: .caseInsensitive) == .orderedSame
        })
        let resolvedPosition = matchedPosition ?? position
        let resolvedTrade = typedTrade.isEmpty ? resolvedPosition.rawValue : typedTrade
        let fullName = "\(firstName.trimmingCharacters(in: .whitespacesAndNewlines)) \(lastName.trimmingCharacters(in: .whitespacesAndNewlines))".trimmingCharacters(in: .whitespacesAndNewlines)
        let contact = SubcontractorContact(
            id: existingContact?.id ?? UUID(),
            name: fullName,
            email: email.trimmingCharacters(in: .whitespacesAndNewlines),
            contactNumber: phone.trimmingCharacters(in: .whitespacesAndNewlines),
            position: resolvedPosition,
            tradeType: resolvedTrade,
            createdAt: existingContact?.createdAt ?? Date()
        )
        TradeTypeInventory.register(resolvedTrade)
        if let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId {
            Task {
                try? await firebaseBackend.mergeOrganizationTradeTypes([resolvedTrade], organizationId: orgId)
            }
        }
        onSave(contact)
        dismiss()
    }

    private var firmContextCard: some View {
        HStack(spacing: 10) {
            Text(initials(for: firmName))
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(
                    LinearGradient(
                        colors: [Color(red: 0.325, green: 0.29, blue: 0.72), Color(red: 0.50, green: 0.47, blue: 0.87)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(firmName)
                    .font(.system(size: 12, weight: .semibold))
                Text("Adding to this firm's roster")
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(10)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func label(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .textCase(.uppercase)
            .tracking(0.3)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(PPColor.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func rowField(_ label: String, text: Binding<String>, autocap: TextInputAutocapitalization?, keyboard: UIKeyboardType = .default) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            TextField("", text: text)
                .accessibilityIdentifier("subcontractorOperativeEditor.rowField")
                .font(.system(size: 14, weight: .medium))
                .textInputAutocapitalization(autocap)
                .autocorrectionDisabled()
                .keyboardType(keyboard)
        }
        .padding(.vertical, 10)
    }

    private func initials(for fullName: String) -> String {
        let parts = fullName.split(separator: " ").prefix(2)
        let value = parts.compactMap(\.first).map(String.init).joined()
        return value.isEmpty ? "SC" : value
    }
}
