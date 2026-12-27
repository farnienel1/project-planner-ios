//
//  MaterialsSendListSheet.swift
//  Project Planner
//

import SwiftUI

struct MaterialsSendListSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var smartCache: SmartCacheService

    let project: Project
    let materials: [MaterialItem]
    var materialsDay: Date?
    /// The lines ticked when the list opens.
    @Binding var tickedIds: Set<UUID>
    @Binding var isPresented: Bool

    @State private var wholesalers: [Wholesaler] = []
    @State private var selectedContactIds: Set<UUID> = []
    struct OneOffRecipient: Identifiable, Hashable {
        let id = UUID()
        var name: String
        var email: String
    }

    @State private var oneOffRecipients: [OneOffRecipient] = []
    @State private var newRecipientName = ""
    @State private var newEmail = ""
    @State private var selectedMaterialIds: Set<UUID> = []
    @State private var materialSelectionExpanded = false
    @State private var isSending = false
    @State private var showingMultipleWholesalerAlert = false
    @State private var pendingRequestType: MaterialOrderRequest.RequestType?
    @State private var resendDialog: ResendDialogState?
    @State private var sendConfirmation: SendConfirmationState?
    @State private var expandedWholesalerIds: Set<UUID> = []
    @State private var sendAsPlainText = false
    @State private var requiredDeliveryAt: Date?
    @State private var sendErrorMessage: String?
    @FocusState private var focusedOneOffField: OneOffField?

    private enum OneOffField: Hashable { case name, email }
    private static let oneOffAddAnchor = "materialsSendList.oneOffAddAnchor"
    @State private var showingWhatsApp = false

    struct ResendDialogState: Identifiable {
        let id = UUID()
        let requestType: MaterialOrderRequest.RequestType
        let alreadyQuoted: [MaterialItem]
        let alreadyOrdered: [MaterialItem]
        let fresh: [MaterialItem]

        var alreadySent: [MaterialItem] { alreadyQuoted + alreadyOrdered }
    }

    struct SendConfirmationState: Identifiable {
        let id = UUID()
        let requestType: MaterialOrderRequest.RequestType
        let itemCount: Int
        let recipientCount: Int
        /// Not sent yet: the request waits in the offline outbox and is emailed by the next sync.
        var queuedForSync = false
        /// Queued while the phone had signal (the connection dropped, or an earlier press is still sending), not
        /// because it was offline. Changes the wording only.
        var queuedWhileOnline = false
        /// The request carries a `requestId`, so the function never emails it twice.
        var hasRequestId = true
        /// Addresses the email service refused while the others went: not counted in `recipientCount`, named on their own.
        var refused: [String] = []
    }

    var body: some View {
        NavigationStack {
            // The send bar is a bottom safe-area inset, not an overlay: the scroll view's content ends above
            // the bar (whatever its height), so every field and the one-off "Add" button can be scrolled
            // into view on small phones. While a one-off field is being typed in, the bar steps aside so the
            // keyboard and the field share the screen; it comes back when the keyboard is dismissed.
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        projectCard
                        MaterialRequiredDeliveryEditor(deliveryAt: $requiredDeliveryAt)
                        wholesalerSection
                        oneOffSection
                    }
                    .padding(16)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: focusedOneOffField) { _, field in
                    guard field != nil else { return }
                    withAnimation { proxy.scrollTo(Self.oneOffAddAnchor, anchor: .bottom) }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if focusedOneOffField == nil {
                    footerBar
                }
            }
            // Behind the success state the form (and its Send buttons) is hidden from VoiceOver and taps, so it
            // cannot be sent twice.
            .accessibilityHidden(sendConfirmation != nil)
            .allowsHitTesting(sendConfirmation == nil)
            // The success state fills this sheet instead of opening a second, half-height sheet on top of it
            // (that stacked look — a narrow card over a wider sheet — read as broken). Same content as before.
            .overlay {
                if let conf = sendConfirmation {
                    MaterialsSendConfirmationView(
                        project: project,
                        confirmation: conf,
                        wholesalers: wholesalers,
                        selectedContactIds: selectedContactIds,
                        oneOffRecipients: effectiveOneOffRecipients,
                        onDone: {
                            sendConfirmation = nil
                            isPresented = false
                            NotificationCenter.default.post(name: NSNotification.Name("reloadMaterials"), object: nil)
                        }
                    )
                    .accessibilityAddTraits(.isModal)
                    .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: sendConfirmation?.id)
            .interactiveDismissDisabled(sendConfirmation != nil)
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle(sendConfirmation == nil ? "Send list" : "")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if sendConfirmation == nil {
                        Button("Cancel") { isPresented = false }
                            .foregroundStyle(.white)
                            .accessibilityIdentifier("materialsSendList.cancel")
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focusedOneOffField = nil }
                        .accessibilityIdentifier("materialsSendList.keyboardDone")
                }
            }
            .task {
                await loadWholesalers()
                selectedMaterialIds = Set(materials.map(\.id)).intersection(tickedIds)
            }
            .alert("Multiple wholesalers", isPresented: $showingMultipleWholesalerAlert) {
                Button("OK", role: .cancel) {}
                    .accessibilityIdentifier("materialsSendList.ok")
            } message: {
                Text("Orders can only go to one wholesaler at a time.")
            }
            .sheet(item: $resendDialog) { dialog in
                MaterialsResendIncludeExcludeSheet(
                    dialog: dialog,
                    onContinue: { materialIds in
                        queueSend(type: dialog.requestType, materialIds: materialIds)
                    },
                    onCancel: { resendDialog = nil }
                )
            }
            .alert("Could not send", isPresented: Binding(
                get: { sendErrorMessage != nil },
                set: { if !$0 { sendErrorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { sendErrorMessage = nil }
                    .accessibilityIdentifier("materialsSendList.sendErrorOk")
            } message: {
                Text(sendErrorMessage ?? "")
            }
            .sheet(isPresented: $showingWhatsApp) {
                MaterialsWhatsAppSheet(
                    project: project,
                    materials: materials.filter { selectedMaterialIds.contains($0.id) },
                    recipients: whatsAppRecipients,
                    deliveryAt: requiredDeliveryAt,
                    wholesalers: wholesalers,
                    onContactPhoneSaved: { Task { await loadWholesalers() } }
                )
                .environmentObject(userStore)
                .environmentObject(firebaseBackend)
            }
        }
    }

    private var projectCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(project.jobNumber)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MaterialsOrderingTheme.primary)
                Text(project.siteName)
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Menu {
                    ForEach(materials) { material in
                        let selected = selectedMaterialIds.contains(material.id)
                        Button {
                            if selected { selectedMaterialIds.remove(material.id) }
                            else { selectedMaterialIds.insert(material.id) }
                        } label: {
                            Label(material.material, systemImage: selected ? "checkmark.square.fill" : "square")
                        }
                            .accessibilityIdentifier("materialsSendList.row.\(material.id).checkmarkSquareFill")
                    }
                } label: {
                    Text("\(selectedMaterialIds.count) item\(selectedMaterialIds.count == 1 ? "" : "s")")
                        .font(.system(size: 10, weight: .medium))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(MaterialsOrderingTheme.successTint)
                        .foregroundStyle(MaterialsOrderingTheme.success)
                        .clipShape(Capsule())
                }
                    .accessibilityIdentifier("materialsSendList.checkmarkSquareFill")
            }
            Text(project.displaySiteAddress)
                .font(.system(size: 10))
                .foregroundStyle(MaterialsOrderingTheme.muted)
            if !materials.isEmpty {
                Button {
                    materialSelectionExpanded.toggle()
                } label: {
                    HStack {
                        Text("Materials in this send")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(MaterialsOrderingTheme.muted)
                        Spacer()
                        Image(systemName: materialSelectionExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(MaterialsOrderingTheme.muted)
                    }
                }
                .accessibilityIdentifier("materialsSendList.materialsInThisSend")
                .buttonStyle(.plain)
            }
            if materialSelectionExpanded {
                VStack(spacing: 8) {
                    ForEach(materials) { item in
                        let isSelected = selectedMaterialIds.contains(item.id)
                        HStack(alignment: .top, spacing: 8) {
                            Button {
                                if isSelected {
                                    selectedMaterialIds.remove(item.id)
                                } else {
                                    selectedMaterialIds.insert(item.id)
                                }
                            } label: {
                                Image(systemName: isSelected ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(isSelected ? MaterialsOrderingTheme.primary : MaterialsOrderingTheme.disabled)
                            }
                            .accessibilityLabel(item.material)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .accessibilityIdentifier("materialsSendList.row.\(item.id).checkmarkSquareFill")
                            .buttonStyle(.plain)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.material)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(isSelected ? MaterialsOrderingTheme.ink : MaterialsOrderingTheme.muted)
                                // RULEBOOK 1.48.0 `materialLineText`: what is being sent ("2no 50m drums").
                                Text(item.quantityText)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(MaterialsOrderingTheme.primary)
                                HStack(spacing: 6) {
                                    MaterialsStatusPill(status: item.status)
                                    if let sentAt = item.lastSentAt {
                                        Text(sentAt.organizationText(date: .abbreviated, time: .shortened))
                                            .font(.system(size: 10))
                                            .foregroundStyle(MaterialsOrderingTheme.muted)
                                    }
                                }
                            }
                            Spacer()
                        }
                        .opacity(isSelected ? 1 : 0.6)
                    }
                }
                .padding(8)
                .background(MaterialsOrderingTheme.cardBackground)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(14)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
    }

    private var wholesalerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("WHOLESALERS · \(selectedContactIds.count) selected")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            VStack(spacing: 0) {
                ForEach(wholesalers) { wholesaler in
                    wholesalerGroupRow(wholesaler: wholesaler)
                    if wholesaler.id != wholesalers.last?.id {
                        Divider()
                    }
                }
            }
            .background(PPColor.card)
            .clipShape(RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
        }
    }

    private func wholesalerGroupRow(wholesaler: Wholesaler) -> some View {
        let expanded = expandedWholesalerIds.contains(wholesaler.id)
        let selectedInGroup = wholesaler.contacts.filter { selectedContactIds.contains($0.id) }.count
        return VStack(spacing: 0) {
            Button {
                if expanded { expandedWholesalerIds.remove(wholesaler.id) }
                else { expandedWholesalerIds.insert(wholesaler.id) }
            } label: {
                HStack(spacing: 10) {
                    Text(String(wholesaler.name.prefix(2)).uppercased())
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: PPMetrics.menuIcon, height: PPMetrics.menuIcon)
                        .background(MaterialsOrderingTheme.primaryGradient)
                        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.menuIcon * 0.29, style: .continuous))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(wholesaler.name)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(MaterialsOrderingTheme.ink)
                        Text("\(wholesaler.contacts.count) contact\(wholesaler.contacts.count == 1 ? "" : "s")")
                            .font(.system(size: 10))
                            .foregroundStyle(MaterialsOrderingTheme.muted)
                    }
                    Spacer()
                    if selectedInGroup > 0 {
                        Text("\(selectedInGroup) selected")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(MaterialsOrderingTheme.primary)
                    }
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MaterialsOrderingTheme.muted)
                }
                .padding(.vertical, 11)
                .padding(.horizontal, 12)
            }
            .accessibilityIdentifier("materialsSendList.row.\(wholesaler.id).contact")
            .buttonStyle(.plain)
            if expanded {
                ForEach(wholesaler.contacts) { contact in
                    wholesalerContactRow(wholesaler: wholesaler, contact: contact)
                    if contact.id != wholesaler.contacts.last?.id {
                        Divider().padding(.leading, 50)
                    }
                }
            }
        }
    }

    private func wholesalerContactRow(wholesaler: Wholesaler, contact: WholesalerContact) -> some View {
        let selected = selectedContactIds.contains(contact.id)
        return Button {
            if selected { selectedContactIds.remove(contact.id) }
            else { selectedContactIds.insert(contact.id) }
        } label: {
            HStack(spacing: 10) {
                Color.clear.frame(width: PPMetrics.menuIcon, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(contact.name)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(MaterialsOrderingTheme.ink)
                    Text(contact.email)
                        .font(.system(size: 10))
                        .foregroundStyle(MaterialsOrderingTheme.muted)
                        .lineLimit(1)
                }
                Spacer()
                Image(systemName: selected ? "checkmark.square.fill" : "square")
                    .foregroundStyle(selected ? MaterialsOrderingTheme.primary : MaterialsOrderingTheme.disabled)
            }
            .padding(.vertical, 9)
            .padding(.horizontal, 12)
            .padding(.leading, 4)
        }
        .accessibilityIdentifier("materialsSendList.row.\(wholesaler.id).checkmarkSquareFill")
        .buttonStyle(.plain)
    }

    private var oneOffSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("ONE-OFF EMAIL · not saved to wholesalers")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
            ForEach(oneOffRecipients) { recipient in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(recipient.name.isEmpty ? "No name" : recipient.name)
                            .font(.system(size: 12, weight: .medium))
                        Text(recipient.email)
                            .font(.system(size: 11))
                            .foregroundStyle(MaterialsOrderingTheme.muted)
                    }
                    Spacer()
                    Button { oneOffRecipients.removeAll { $0.id == recipient.id } } label: {
                        Image(systemName: "xmark")
                    }
                        .accessibilityLabel("Remove \(recipient.name.isEmpty ? recipient.email : recipient.name)")
                        .accessibilityIdentifier("materialsSendList.row.\(recipient.id).close")
                }
                .padding(12)
                .background(PPColor.card)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            VStack(spacing: 8) {
                TextField("Name (for email greeting)", text: $newRecipientName)
                    .accessibilityIdentifier("materialsSendList.nameForEmailGreeting")
                    .focused($focusedOneOffField, equals: .name)
                    .submitLabel(.next)
                    .onSubmit { focusedOneOffField = .email }
                TextField("Email", text: $newEmail)
                    .accessibilityIdentifier("materialsSendList.email")
                    .focused($focusedOneOffField, equals: .email)
                    .submitLabel(.done)
                    .onSubmit { focusedOneOffField = nil }
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                if oneOffNeedsName {
                    // Web parity: an email without a name is not sent until it has one.
                    Text(CanonicalBusinessEngine.materialOneOffNeedsNameMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityIdentifier("materialsSendList.oneOffNeedsName")
                }
                if oneOffRecipients.count >= CanonicalBusinessEngine.materialOrderTypedRecipientsMax {
                    Text(CanonicalBusinessEngine.materialOrderTypedRecipientsMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(MaterialsOrderingTheme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button("Add") {
                    guard typedOneOff != nil else { return }
                    let added = oneOffAdded
                    if let message = added.message {
                        sendErrorMessage = message
                        return
                    }
                    oneOffRecipients = added.rows
                    newRecipientName = ""
                    newEmail = ""
                }
                .accessibilityIdentifier("materialsSendList.add")
                .disabled(typedOneOff == nil)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .id(Self.oneOffAddAnchor)
            }
            .padding(12)
            .background(PPColor.card)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private var footerBar: some View {
        VStack(spacing: 9) {
            Toggle(isOn: $sendAsPlainText) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Send Material List in Plain Text")
                        .font(.system(size: 13, weight: .medium))
                    Text(sendAsPlainText
                         ? "Email will be plain text (no styled layout)."
                         : "Email will use the styled HTML layout.")
                        .font(.system(size: 11))
                        .foregroundStyle(MaterialsOrderingTheme.muted)
                }
            }
            .accessibilityIdentifier("materialsSendList.sendMaterialListInPlainText")
            .tint(MaterialsOrderingTheme.primary)
            HStack {
                Text("\(selectedMaterialIds.count) item\(selectedMaterialIds.count == 1 ? "" : "s") · \(recipientCount) recipient\(recipientCount == 1 ? "" : "s")")
                    .font(.system(size: 11))
                    .foregroundStyle(MaterialsOrderingTheme.muted)
                Spacer()
                if let cutOffLabel {
                    Text(cutOffLabel)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MaterialsOrderingTheme.primary)
                }
            }
            HStack(spacing: 8) {
                Button { beginSend(type: .quote) } label: {
                    Label("Quote", systemImage: "doc.text")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("materialsSendList.quote")
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .tint(MaterialsOrderingTheme.primary)
                Button { beginSend(type: .order) } label: {
                    Label("Order", systemImage: "paperplane.fill")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("materialsSendList.order")
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(MaterialsOrderingTheme.success)
            }
            // RULEBOOK §2: quote and order emails are online only (not in `OFFLINE_ACTIONS`), never queued.
            .disabled(selectedMaterialIds.isEmpty || recipientCount == 0 || isSending || !canSendOrders
                || !OfflinePolicy.isEnabled(.sendMaterialRequest, isOnline: smartCache.isOnline))
            if MaterialWhatsAppRulebook.isAvailable {
                Button {
                    beginWhatsApp()
                } label: {
                    Label("Send via WhatsApp", systemImage: "message.fill")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("materialsSendList.whatsApp")
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .tint(MaterialsOrderingTheme.success)
                .disabled(selectedMaterialIds.isEmpty || isSending)
                Text("Opens WhatsApp with the message prepared. You press Send there — this does not mark the list as sent.")
                    .font(.system(size: 10))
                    .foregroundStyle(MaterialsOrderingTheme.muted)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(PPColor.card.ignoresSafeArea(edges: .bottom))
        .overlay(Rectangle().frame(height: 0.5).foregroundStyle(Color(.separator)), alignment: .top)
    }

    /// Selected wholesaler contacts, then one-off recipients (web `buildRecipientSnapshots`).
    private var whatsAppRecipients: [MaterialWhatsAppRulebook.Recipient] {
        var rows: [MaterialWhatsAppRulebook.Recipient] = []
        for wholesaler in wholesalers {
            for contact in wholesaler.contacts where selectedContactIds.contains(contact.id) {
                rows.append(MaterialWhatsAppRulebook.Recipient(
                    id: contact.id.uuidString,
                    name: contact.name,
                    wholesalerName: wholesaler.name,
                    phone: contact.phone ?? ""
                ))
            }
        }
        for recipient in effectiveOneOffRecipients {
            rows.append(MaterialWhatsAppRulebook.Recipient(
                id: recipient.id.uuidString,
                name: recipient.name,
                wholesalerName: nil,
                phone: ""
            ))
        }
        return rows
    }

    private func beginWhatsApp() {
        guard !selectedMaterialIds.isEmpty else { return }
        guard !whatsAppRecipients.isEmpty else {
            sendErrorMessage = "Select a wholesaler contact or add a one-off recipient first."
            return
        }
        showingWhatsApp = true
    }

    /// RULEBOOK 1.15.0 §16 `canSendMaterialOrders`: admins and super admins outside operative mode, and managers.
    private var canSendOrders: Bool {
        guard let user = userStore.currentUser else { return false }
        return CanonicalBusinessEngine.canSendMaterialOrders(UserStore.staffAccountRole(for: user))
    }

    /// A filled-in one-off row (name + email, `materialOneOffRecipient`): counts without pressing Add (web parity).
    private var typedOneOff: OneOffRecipient? {
        CanonicalBusinessEngine.materialOneOffRecipient(name: newRecipientName, email: newEmail)
            .map { OneOffRecipient(name: $0.name, email: $0.email) }
    }

    /// RULEBOOK 1.160.0 §28 (owner 23 Dec) `materialOneOffRecipientsWith`: the one-off rows with the typed one, for Add and
    /// for the send. An address already listed is replaced, so a wrong name can be corrected; a fourth typed address is
    /// refused with `message`, and nothing is added or sent.
    private var oneOffAdded: (rows: [OneOffRecipient], message: String?) {
        guard let typed = typedOneOff else { return (oneOffRecipients, nil) }
        let all = oneOffRecipients + [typed]
        guard let answer = CanonicalBusinessEngine.materialOneOffRecipientsWith(
            listed: oneOffRecipients.map(\.email),
            typed: typed.email,
            savedContactEmails: wholesalers.flatMap(\.contacts).map(\.email),
            senderEmail: userStore.currentUser?.email
        ) else { return (all, nil) }
        return (answer.order.map { all[$0] }, answer.message)
    }

    /// One-off recipients the send uses: the added rows plus a filled-in row not yet added.
    private var effectiveOneOffRecipients: [OneOffRecipient] {
        oneOffAdded.rows
    }

    /// An email typed without a name: shown as a hint, not sent (`materialOneOffNeedsName`).
    private var oneOffNeedsName: Bool {
        CanonicalBusinessEngine.materialOneOffNeedsName(name: newRecipientName, email: newEmail)
    }

    private var recipientCount: Int {
        selectedContactIds.count + effectiveOneOffRecipients.count
    }

    private var cutOffLabel: String? {
        guard let clock = OrgMaterialCutOff.resolve(
            stored: firebaseBackend.currentOrganization?.settings.materialCutOff,
            organizationLoaded: firebaseBackend.currentOrganization != nil
        ), let label = CanonicalBusinessEngine.formatMaterialCutOffClock(clock) else {
            return nil
        }
        return "Cut-off \(label)"
    }

    private func loadWholesalers() async {
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        // A read that failed leaves the list as it was.
        if let read = try? await firebaseBackend.loadWholesalers(organizationId: organizationId) { wholesalers = read }
    }

    private func beginSend(type: MaterialOrderRequest.RequestType) {
        guard !selectedMaterialIds.isEmpty, recipientCount > 0 else { return }
        guard canSendOrders else {
            sendErrorMessage = "Only admins and managers can send quotes and orders."
            return
        }
        // RULEBOOK 1.160.0 §28: a fourth typed address is said, and nothing is sent; never to the first three alone.
        if let message = oneOffAdded.message {
            sendErrorMessage = message
            return
        }
        // RULEBOOK 1.15.0 §16 `materialOrderRecipientCheck`: saved wholesaler contacts, the sender's copy, at most 3
        // typed addresses (also enforced by the email function).
        let selectedEmails = wholesalers.flatMap(\.contacts)
            .filter { selectedContactIds.contains($0.id) }
            .map(\.email)
        if let check = CanonicalBusinessEngine.materialOrderRecipientCheck(
            recipients: selectedEmails + effectiveOneOffRecipients.map(\.email),
            savedContactEmails: wholesalers.flatMap(\.contacts).map(\.email),
            senderEmail: userStore.currentUser?.email
        ), !check.ok {
            sendErrorMessage = check.message ?? "Check the recipients and try again."
            return
        }
        if type == .order {
            let wholesalerIds = Set(wholesalers.compactMap { w in
                w.contacts.contains(where: { selectedContactIds.contains($0.id) }) ? w.id : nil
            })
            if wholesalerIds.count > 1 {
                showingMultipleWholesalerAlert = true
                return
            }
        }
        let selected = materials.filter { selectedMaterialIds.contains($0.id) }
        let alreadyQuoted = selected.filter { $0.status == .sentForQuote }
        let alreadyOrdered = selected.filter { $0.status == .ordered }
        let fresh = selected.filter { $0.status == .draft }
        let needsDialog = type == .quote
            ? !alreadyQuoted.isEmpty
            : (!alreadyQuoted.isEmpty || !alreadyOrdered.isEmpty)
        if needsDialog {
            resendDialog = ResendDialogState(
                requestType: type,
                alreadyQuoted: alreadyQuoted,
                alreadyOrdered: alreadyOrdered,
                fresh: fresh
            )
        } else {
            queueSend(type: type, materialIds: selected.map(\.id))
        }
    }

    private func queueSend(type: MaterialOrderRequest.RequestType, materialIds: [UUID]) {
        resendDialog = nil
        guard !materialIds.isEmpty else { return }
        proceedSend(type: type, materialIds: materialIds)
    }

    private func orderDeliveryInstant(for type: MaterialOrderRequest.RequestType) -> Date? {
        guard CanonicalBusinessEngine.materialOrderIncludesDeliveryRequired(type.rawValue) == true else { return nil }
        return requiredDeliveryAt
    }

    private func proceedSend(type: MaterialOrderRequest.RequestType, materialIds: [UUID]) {
        resendDialog = nil
        guard !materialIds.isEmpty else { return }
        isSending = true
        let items = materials.filter { materialIds.contains($0.id) }
        var contacts = wholesalers.flatMap(\.contacts).filter { selectedContactIds.contains($0.id) }
        for recipient in effectiveOneOffRecipients {
            contacts.append(WholesalerContact(name: recipient.name, email: recipient.email))
        }
        let userName = userStore.currentUser?.fullName ?? "Unknown"
        let userPhone = userStore.currentUser?.mobileNumber?.trimmingCharacters(in: .whitespacesAndNewlines)
        let userEmail = userStore.currentUser?.email ?? ""
        let orgName = firebaseBackend.currentOrganization?.name ?? ""

        var request = MaterialOrderRequest(
            projectId: project.id,
            projectNumber: project.jobNumber,
            projectName: project.siteName,
            siteAddress: project.siteAddress,
            materials: items,
            requestType: type,
            // Owner 23 Dec: the sender's name only, never their phone, email or company.
            sentBy: userName,
            recipientContacts: contacts,
            senderName: userName,
            senderEmail: userEmail,
            senderPhone: userPhone?.isEmpty == false ? userPhone : nil,
            senderCompany: orgName,
            companyLogoURL: firebaseBackend.currentOrganization?.companyLogoURL,
            sendAsPlainText: sendAsPlainText,
            requiredDeliveryDate: orderDeliveryInstant(for: type)
        )
        let recipientSnapshots = buildRecipientSnapshots(for: contacts)
        let calendar = OrganizationRulebookContext.calendar
        let dayForHistory: Date = {
            if let materialsDay {
                return calendar.startOfDay(for: materialsDay)
            }
            let days = items.map { calendar.startOfDay(for: $0.date) }
            return days.min() ?? calendar.startOfDay(for: Date())
        }()
        let sendRecord = MaterialSendRecord(
            projectId: project.id,
            requestType: type,
            materialsDate: dayForHistory,
            deliveryRequiredAt: orderDeliveryInstant(for: type),
            sentBy: userName,
            recipients: recipientSnapshots,
            lines: items.map(\.sendLineSnapshot)
        )
        // One `sendEmail` request id per email (web functions/email/requestDedupe.js): the send record's id, unless an
        // earlier press of this same email was not confirmed (an online timeout) — then that press's id, so the function
        // answers from the first send instead of emailing the wholesaler again. Kept if the send is queued.
        let contentSignature = MaterialRequestEmailPayload.contentSignature(request, senderEmail: userEmail)
        request.requestId = MaterialRequestRetryIds.requestId(signature: contentSignature, fresh: sendRecord.id.uuidString)

        Task {
            guard let organizationId = MaterialOfflineService.resolvedOrganizationId(firebaseBackend: firebaseBackend) else {
                await MainActor.run { isSending = false }
                return
            }
            let wasOnline = smartCache.isOnline
            do {
                let (result, refused) = try await MaterialOfflineService.sendMaterialRequest(
                    request,
                    sendRecord: sendRecord,
                    organizationId: organizationId,
                    firebaseBackend: firebaseBackend,
                    isOnline: wasOnline
                )
                await MainActor.run {
                    isSending = false
                    // Sent, or queued with its own request id: a later press of this email is a new request.
                    MaterialRequestRetryIds.confirmed(signature: contentSignature)
                    Feedback.saved(true, pendingSync: result == .queuedForSync)
                    if result == .queuedForSync {
                        sendConfirmation = SendConfirmationState(
                            requestType: type,
                            itemCount: items.count,
                            recipientCount: contacts.count,
                            queuedForSync: true,
                            queuedWhileOnline: wasOnline,
                            hasRequestId: MaterialRequestEmailPayload.requestIdValue(request.requestId) != nil
                        )
                        NotificationCenter.default.post(
                            name: NSNotification.Name("materialSendHistoryDidChange"),
                            object: nil
                        )
                        return
                    }
                    sendConfirmation = SendConfirmationState(
                        requestType: type,
                        itemCount: items.count,
                        recipientCount: sendRecord.leavingOut(refused: refused).recipients.count,
                        refused: refused
                    )
                    NotificationCenter.default.post(
                        name: NSNotification.Name("materialSendHistoryDidChange"),
                        object: nil
                    )
                }
            } catch {
                await MainActor.run {
                    isSending = false
                    sendErrorMessage = MaterialOfflineService.sendFailureMessage(error)
                    Feedback.saved(false)
                }
            }
        }
    }

    private func buildRecipientSnapshots(for contacts: [WholesalerContact]) -> [MaterialSendRecipientSnapshot] {
        contacts.map { contact in
            let wholesalerName = wholesalers.first { wholesaler in
                wholesaler.contacts.contains(where: { $0.id == contact.id })
            }?.name
            return MaterialSendRecipientSnapshot(
                name: contact.name,
                email: contact.email,
                wholesalerName: wholesalerName
            )
        }
    }
}

struct MaterialRequiredDeliveryEditor: View {
    @Binding var deliveryAt: Date?
    var showsCard: Bool = true

    private var londonCalendar: Calendar { CanonicalBusinessEngine.businessCalendar }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What day and time is the material delivery required")
                .font(.system(size: 13, weight: .medium))
            Text("Used on orders only. Quotes ask the wholesaler to confirm availability and time.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            if deliveryAt != nil {
                DatePicker("Day", selection: dayBinding, displayedComponents: .date)
                    .closesCalendarOnDayPick(dayBinding.wrappedValue)
                    .accessibilityIdentifier("materialRequiredDeliveryDate.requiredDeliveryDate")
                DatePicker("Time", selection: timeBinding, displayedComponents: .hourAndMinute)
                    .accessibilityIdentifier("materialRequiredDeliveryDate.requiredDeliveryTime")
                if let deliveryAt,
                   let label = CanonicalBusinessEngine.formatMaterialDeliveryRequired(deliveryAt) {
                    Text(label)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Required delivery time is unavailable.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(showsCard ? 14 : 0)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(showsCard ? PPColor.card : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: CGFloat(showsCard ? PPMetrics.rowCardRadius : 0), style: .continuous))
        .environment(\.calendar, londonCalendar)
        .environment(\.timeZone, londonCalendar.timeZone)
        .onAppear(perform: fillDefaultIfEmpty)
    }

    private func fillDefaultIfEmpty() {
        guard deliveryAt == nil else { return }
        deliveryAt = CanonicalBusinessEngine.defaultMaterialDeliveryRequiredAt(now: Date())
    }

    private var dayBinding: Binding<Date> {
        Binding(
            get: { deliveryAt ?? Date(timeIntervalSince1970: 0) },
            set: { picked in
                guard let current = deliveryAt,
                      let dayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(picked),
                      let minutes = CanonicalBusinessEngine.clockMinutesFromDeliveryInstant(current),
                      let next = CanonicalBusinessEngine.materialDeliveryInstant(dayKey: dayKey, clockMinutes: minutes) else {
                    return
                }
                deliveryAt = next
            }
        )
    }

    private var timeBinding: Binding<Date> {
        Binding(
            get: { deliveryAt ?? Date(timeIntervalSince1970: 0) },
            set: { picked in
                guard let current = deliveryAt,
                      let dayKey = CanonicalBusinessEngine.dayKeyInOrganizationZone(current),
                      let minutes = CanonicalBusinessEngine.clockMinutesFromDeliveryInstant(picked),
                      let next = CanonicalBusinessEngine.materialDeliveryInstant(dayKey: dayKey, clockMinutes: minutes) else {
                    return
                }
                deliveryAt = next
            }
        )
    }
}

private struct MaterialsResendIncludeExcludeSheet: View {
    let dialog: MaterialsSendListSheet.ResendDialogState
    let onContinue: ([UUID]) -> Void
    let onCancel: () -> Void

    @State private var excludedMaterialIds: Set<UUID> = []

    private var previouslySentMaterials: [MaterialItem] {
        dialog.alreadyQuoted + dialog.alreadyOrdered
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(headline)
                        .font(.headline)
                    Text(subheadline)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    if !dialog.alreadyQuoted.isEmpty {
                        materialSection(
                            title: "Already sent for quote",
                            subtitle: "Tap the red × to exclude an item from this send.",
                            items: dialog.alreadyQuoted,
                            tint: MaterialsOrderingTheme.primary
                        )
                    }

                    if !dialog.alreadyOrdered.isEmpty {
                        materialSection(
                            title: "Already ordered",
                            subtitle: "Tap the red × to exclude an item from this send.",
                            items: dialog.alreadyOrdered,
                            tint: MaterialsOrderingTheme.success
                        )
                    }

                    if !dialog.fresh.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("New items")
                                .font(.subheadline.weight(.semibold))
                            ForEach(dialog.fresh) { item in
                                materialRow(item, isExcluded: false, canToggle: false)
                            }
                        }
                    }
                }
                .padding(20)
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Review materials")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: onCancel)
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("materialsResendIncludeExclude.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Continue") {
                        onContinue(selectedMaterialIds)
                    }
                    .fontWeight(.semibold)
                    .accessibilityIdentifier("materialsResendIncludeExclude.continue")
                    .disabled(selectedMaterialIds.isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var selectedMaterialIds: [UUID] {
        let sentIncluded = previouslySentMaterials
            .filter { !excludedMaterialIds.contains($0.id) }
            .map(\.id)
        return sentIncluded + dialog.fresh.map(\.id)
    }

    private var headline: String {
        let hasQuotes = !dialog.alreadyQuoted.isEmpty
        let hasOrders = !dialog.alreadyOrdered.isEmpty
        if hasQuotes && hasOrders {
            return "Some items have been quoted and some have been ordered"
        }
        if hasOrders {
            return "Some items on this list have already been ordered"
        }
        return "Some items on this list have already been sent for quote"
    }

    private var subheadline: String {
        if dialog.requestType == .quote {
            return "Choose which previously sent items to include in this quote request."
        }
        return "Choose which previously sent items to include in this order."
    }

    @ViewBuilder
    private func materialSection(
        title: String,
        subtitle: String,
        items: [MaterialItem],
        tint: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(tint).frame(width: 8, height: 8)
                Text(title)
                    .font(.subheadline.weight(.semibold))
            }
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(items) { item in
                materialRow(
                    item,
                    isExcluded: excludedMaterialIds.contains(item.id),
                    canToggle: true
                )
            }
        }
    }

    private func materialRow(_ item: MaterialItem, isExcluded: Bool, canToggle: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.material)
                    .font(.subheadline.weight(.medium))
                    .strikethrough(isExcluded, color: .secondary)
                    .foregroundStyle(isExcluded ? .secondary : .primary)
                // RULEBOOK 1.48.0 `materialLineText`.
                Text(item.quantityText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(item.status.displayLabel)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if canToggle {
                Button {
                    if excludedMaterialIds.contains(item.id) {
                        excludedMaterialIds.remove(item.id)
                    } else {
                        excludedMaterialIds.insert(item.id)
                    }
                } label: {
                    Image(systemName: isExcluded ? "plus.circle.fill" : "xmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(isExcluded ? MaterialsOrderingTheme.primary : .red)
                }
                .accessibilityIdentifier("materialsResendIncludeExclude.plusCircleFill")
                .buttonStyle(.plain)
                .accessibilityLabel(isExcluded ? "Include \(item.material)" : "Exclude \(item.material)")
            }
        }
        .padding(14)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct MaterialsSendConfirmationView: View {
    let project: Project
    let confirmation: MaterialsSendListSheet.SendConfirmationState
    let wholesalers: [Wholesaler]
    let selectedContactIds: Set<UUID>
    let oneOffRecipients: [MaterialsSendListSheet.OneOffRecipient]
    let onDone: () -> Void

    static func headline(_ confirmation: MaterialsSendListSheet.SendConfirmationState) -> String {
        if confirmation.queuedForSync {
            if confirmation.queuedWhileOnline {
                return confirmation.requestType == .quote ? "Quote not confirmed yet" : "Order not confirmed yet"
            }
            return confirmation.requestType == .quote ? "Quote not sent yet" : "Order not sent yet"
        }
        return confirmation.requestType == .quote ? "Quote sent" : "Order placed"
    }

    static func detail(_ confirmation: MaterialsSendListSheet.SendConfirmationState) -> String {
        let recipients = "\(confirmation.recipientCount) recipient\(confirmation.recipientCount == 1 ? "" : "s")"
        let items = "\(confirmation.itemCount) item\(confirmation.itemCount == 1 ? "" : "s")"
        if confirmation.queuedForSync {
            if confirmation.queuedWhileOnline {
                return "Not confirmed yet — it will be checked and emailed to \(recipients) automatically · \(items)"
            }
            return "No signal — it will be emailed to \(recipients) when you're back online · \(items)"
        }
        return "Sent to \(recipients) · \(items)"
    }

    /// The addresses that did not get it (the email service gives no reason), so nobody waits for an answer from them.
    static func refusedLine(_ confirmation: MaterialsSendListSheet.SendConfirmationState) -> String? {
        confirmation.refused.isEmpty ? nil : "Not sent to \(confirmation.refused.joined(separator: ", "))"
    }

    /// The warning box under a queued send, so "not sent yet" cannot be missed.
    static func queuedWarning(_ confirmation: MaterialsSendListSheet.SendConfirmationState) -> String? {
        guard confirmation.queuedForSync else { return nil }
        let what = confirmation.requestType == .quote ? "quote" : "order"
        // Queued with signal (a dropped connection, or an earlier press still sending): it may already have gone.
        let state = confirmation.queuedWhileOnline
            ? "The wholesaler may not have received this \(what) yet."
            : "The wholesaler has NOT received this \(what) yet."
        let once = confirmation.hasRequestId ? " It is never emailed twice." : ""
        return "\(state) It is waiting on this phone and shows as \"Pending sync\" at the top of the app until it is confirmed.\(once) Keep the app open with signal, or check the queue there."
    }

    var body: some View {
        VStack(spacing: 16) {
            Spacer(minLength: 0)
            if confirmation.queuedForSync {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
            } else {
                PPIconTile(symbol: "checkmark", family: .sites, size: PPMetrics.quickActionIcon, lifted: true)
            }
            Text(Self.headline(confirmation))
                .font(.system(.title2, design: .rounded))
                .fontWeight(.bold)
                .foregroundStyle(confirmation.queuedForSync ? Color.orange : Color.primary)
            Text(Self.detail(confirmation))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if let refused = Self.refusedLine(confirmation) {
                Text(refused)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("materialsSendConfirmation.refused")
            }
            if let warning = Self.queuedWarning(confirmation) {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "icloud.and.arrow.up")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(warning)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(14)
                .background(Color.orange.opacity(0.15))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Color.orange, lineWidth: 1.5)
                )
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("materialsSendConfirmation.notSentYet")
            }
            Button("Done", action: onDone)
                .accessibilityIdentifier("materialsSendConfirmation.done")
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .tint(MaterialsOrderingTheme.success)
                .padding(.top, 12)
            Spacer(minLength: 0)
            Spacer(minLength: 0)
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(PPColor.page.ignoresSafeArea())
    }
}

