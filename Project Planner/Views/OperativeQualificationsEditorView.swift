import SwiftUI
import UniformTypeIdentifiers

/// How the qualifications editor is presented: full catalog (manage users) vs. my profile flow.
enum OperativeQualificationsPresentation: Equatable {
    /// Admin/manager editing a staff member's assigned qualifications.
    case manageQualifications
    /// Only assigned qualifications on the main screen; add via catalog sheet ("My Qualifications").
    case myQualifications
}

struct OperativeQualificationsEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var smartCache: SmartCacheService

    let operative: Operative
    let title: String
    let canEditAssignments: Bool
    var presentation: OperativeQualificationsPresentation = .manageQualifications
    /// When false, content is embedded in a parent `NavigationStack` (Qualifications hub).
    var usesOwnNavigationStack: Bool = true

    @State private var selectedQualifications: Set<Qualification>
    @State private var qualificationExpiryDates: [String: Date]
    @State private var qualificationCertificateURLs: [String: String]
    /// Local temp copies of security-scoped picks, ready to upload on Save.
    @State private var certificateUploadTargets: [String: URL] = [:]
    /// Links of the picked files (by local copy) already in Storage: a Save after a failed one never sends them again.
    @State private var sentCertificates: [URL: String] = [:]
    /// Kept separate from the importer presented flag so dismissing the picker cannot clear the target id before the result arrives.
    @State private var pendingUploadQualificationId: String?
    @State private var showingCertificateImporter = false
    @State private var certificateViewerURL: IdentifiableURL?
    @State private var reportTarget: FileReportTarget?
    @State private var isSaving = false
    @State private var errorMessage: String?

    @State private var baselineQualifications: Set<Qualification>
    @State private var baselineExpiry: [String: Date]
    @State private var baselineCerts: [String: String]

    @State private var showingAssignQualificationsPicker = false
    @State private var showingListFilters = false
    @State private var qualificationSearchText = ""

    /// RULEBOOK 1.50.0 `uploadAllowedHint`: what a certificate may be ("A photo (JPEG, PNG, HEIC or WebP) or a PDF ·
    /// up to 10 MB"); the old "PDF or JPEG only" text predates 1.50.0.
    private static var certificateHint: String {
        let hint = CanonicalBusinessEngine.callJSON(
            "uploadAllowedHint",
            arguments: [StorageUploadPolicy.uploadKind(for: .qualificationCertificate)]
        ) as? String ?? ""
        return hint.isEmpty ? "A photo or a PDF · up to 10 MB" : hint
    }

    /// Issue #16 (17 Nov): how long a save waits before saying so, never "Saving…" for ever. An upload has no such limit:
    /// it stops only after a minute with nothing sent (`putStallWatched`).
    static let writeWaitSeconds: Double = 20
    static let waitingForServerMessage =
        "Saved on this phone, waiting for the server to confirm. Check your connection; it is sent when you are back online. A certificate not uploaded yet stays ready for the next Save."

    /// RULEBOOK 1.50.0: every photo type and PDF.
    private static let allowedCertificateTypes: [UTType] = [.pdf, .jpeg, .png, .heic, .heif, .webP]

    init(
        operative: Operative,
        title: String = "Qualifications",
        canEditAssignments: Bool,
        presentation: OperativeQualificationsPresentation = .manageQualifications,
        usesOwnNavigationStack: Bool = true
    ) {
        self.operative = operative
        self.title = title
        self.canEditAssignments = canEditAssignments
        self.presentation = presentation
        self.usesOwnNavigationStack = usesOwnNavigationStack
        _selectedQualifications = State(initialValue: operative.qualifications)
        // The write map is the stored map plus only what the person changes here (RULEBOOK §1: never re-save what
        // you didn't change). RULEBOOK 1.73.0: the expiry shown is `qualificationExpiryDate` (an expiry kept under
        // another spelling of the id is shown as it is stored); setting or clearing one goes through
        // `withQualificationExpiry`, which removes the other spellings of that id. The assignment's `endDate` is
        // never an expiry.
        _qualificationExpiryDates = State(initialValue: operative.qualificationExpiryDates)
        _qualificationCertificateURLs = State(initialValue: operative.qualificationCertificateURLs)
        _baselineQualifications = State(initialValue: operative.qualifications)
        _baselineExpiry = State(initialValue: operative.qualificationExpiryDates)
        _baselineCerts = State(initialValue: operative.qualificationCertificateURLs)
    }

    private var isMyQualifications: Bool {
        presentation == .myQualifications
    }

    private var hasUnsavedChanges: Bool {
        if !certificateUploadTargets.isEmpty { return true }
        if selectedQualifications != baselineQualifications { return true }
        if !expiryMapsMatch(qualificationExpiryDates, baselineExpiry) { return true }
        if qualificationCertificateURLs != baselineCerts { return true }
        return false
    }

    private func expiryMapsMatch(_ lhs: [String: Date], _ rhs: [String: Date]) -> Bool {
        guard lhs.keys == rhs.keys else { return false }
        let cal = OrganizationRulebookContext.calendar
        return lhs.allSatisfy { id, date in
            guard let other = rhs[id] else { return false }
            return cal.isDate(date, inSameDayAs: other)
        }
    }

    private var qualificationFilterTrimmed: String {
        qualificationSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredSelectedQualifications: [Qualification] {
        let base = sortedSelectedQualifications
        let q = qualificationFilterTrimmed
        if q.isEmpty { return base }
        return base.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        Group {
            if usesOwnNavigationStack {
                NavigationStack {
                    editorForm
                        .navigationTitle(title)
                        .navigationBarTitleDisplayMode(.inline)
                        .ppNavyNavigationBar()
                        .toolbar { editorToolbar }
                }
            } else {
                editorForm
                    .toolbar { editorToolbar }
            }
        }
        .fileImporter(
            isPresented: $showingCertificateImporter,
            allowedContentTypes: Self.allowedCertificateTypes,
            allowsMultipleSelection: false
        ) { result in
            let qualificationId = pendingUploadQualificationId
            pendingUploadQualificationId = nil
            guard let qualificationId else { return }
            switch result {
            case .success(let urls):
                guard let url = urls.first else {
                    errorMessage = "No file was selected."
                    return
                }
                do {
                    let localCopy = try Self.copySecurityScopedCertificateToTemp(url)
                    certificateUploadTargets[qualificationId] = localCopy
                    errorMessage = nil
                } catch {
                    errorMessage = error.localizedDescription
                }
            case .failure(let error):
                errorMessage = "Could not select file: \(error.localizedDescription)"
            }
        }
        .fullScreenCover(isPresented: $showingAssignQualificationsPicker) {
            AssignQualificationsPickerView(selectedQualifications: $selectedQualifications)
                .environmentObject(operativeStore)
                .environmentObject(userStore)
        }
        .sheet(isPresented: $showingListFilters) {
            NavigationStack {
                Form {
                    Section("Qualifications") {
                        TextField("Search qualifications", text: $qualificationSearchText)
                            .accessibilityIdentifier("operativeQualificationsEditor.searchQualifications")
                            .textInputAutocapitalization(.never)
                    }
                }
                .navigationTitle("Filter list")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingListFilters = false }
                            .accessibilityIdentifier("operativeQualificationsEditor.done")
                    }
                }
            }
        }
        .onChange(of: operative.updatedAt) { _, _ in
            guard isMyQualifications, !hasUnsavedChanges else { return }
            applyOperativeSnapshot(operative)
        }
        .task {
            if operativeStore.qualifications.isEmpty {
                operativeStore.loadData()
            }
        }
        .sheet(item: $certificateViewerURL) { item in
            InAppRemoteDocumentViewer(remoteURL: item.url, title: "Certificate")
        }
        .fileReportSheet($reportTarget)
    }

    private var editorForm: some View {
        Form {
            if isMyQualifications {
                myQualificationsQualSection
            } else {
                manageQualificationsSections
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(PPColor.danger)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(PPColor.page.ignoresSafeArea())
    }

    @ToolbarContentBuilder
    private var editorToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            Button {
                showingListFilters = true
            } label: {
                Image(systemName: "line.3.horizontal.decrease.circle")
            }
                .tint(.white)
                .accessibilityLabel("Filter")
                .accessibilityIdentifier("operativeQualificationsEditor.filter")
        }
        if isMyQualifications {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingAssignQualificationsPicker = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityIdentifier("operativeQualificationsEditor.add")
                .tint(.white)
                .disabled(!canEditAssignments)
                .accessibilityLabel("Add qualifications")
            }
            if usesOwnNavigationStack {
                ToolbarItem(placement: .cancellationAction) {
                    if hasUnsavedChanges {
                        Button("Cancel") {
                            revertToBaseline()
                        }
                            .tint(.white)
                            .accessibilityIdentifier("operativeQualificationsEditor.cancel")
                    } else {
                        Button("Done") {
                            dismiss()
                        }
                            .tint(.white)
                            .accessibilityIdentifier("operativeQualificationsEditor.done2")
                    }
                }
            } else if hasUnsavedChanges {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        revertToBaseline()
                    }
                        .tint(.white)
                        .accessibilityIdentifier("operativeQualificationsEditor.cancel2")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isSaving ? "Saving…" : "Save") {
                    Task {
                        let saved = await saveChanges(dismissAfterSave: false, mergeAdditions: nil)
                        // Queued on this phone (server slow): the guide's `savedOffline`; the screen says so.
                        let queued = !saved && errorMessage == Self.waitingForServerMessage
                        Feedback.saved(saved || queued, pendingSync: queued)
                    }
                }
                .accessibilityIdentifier("operativeQualificationsEditor.saving")
                .disabled(isSaving || !canEditAssignments || !hasUnsavedChanges)
                .fontWeight(.semibold)
                .foregroundColor(
                    hasUnsavedChanges && canEditAssignments && !isSaving ? .white : PPColor.onNavySecondary
                )
            }
        } else {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
                    .tint(.white)
                    .accessibilityIdentifier("operativeQualificationsEditor.cancel3")
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isSaving ? "Saving…" : "Save") {
                    Task {
                        let saved = await saveChanges(dismissAfterSave: true, mergeAdditions: nil)
                        // Queued on this phone (server slow): the guide's `savedOffline`; the screen says so.
                        let queued = !saved && errorMessage == Self.waitingForServerMessage
                        Feedback.saved(saved || queued, pendingSync: queued)
                    }
                }
                .accessibilityIdentifier("operativeQualificationsEditor.saving2")
                .disabled(isSaving || !canEditAssignments || !hasUnsavedChanges)
                .fontWeight(.semibold)
                .foregroundColor(
                    hasUnsavedChanges && canEditAssignments && !isSaving ? .white : PPColor.onNavySecondary
                )
            }
        }
    }

    // MARK: - Sections

    @ViewBuilder
    private var manageQualificationsSections: some View {
        Section {
            if operativeStore.qualifications.isEmpty {
                Text(
                    userStore.canManageOrganisationQualifications()
                        ? "No qualification templates yet. Tap Add qualifications, then Add, to create one for the organisation."
                        : "No qualifications available yet. Ask someone who can manage qualifications to add organisation templates first."
                )
                .foregroundStyle(.secondary)
            } else if filteredSelectedQualifications.isEmpty {
                Text(qualificationFilterTrimmed.isEmpty ? "No qualifications assigned yet." : "No qualifications match this filter.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(filteredSelectedQualifications) { qualification in
                    qualificationRow(qualification)
                }
            }

            Button {
                showingAssignQualificationsPicker = true
            } label: {
                Label("Add qualifications", systemImage: "plus.circle.fill")
            }
            .accessibilityIdentifier("operativeQualificationsEditor.add2")
            .buttonStyle(.borderless)
            .disabled(!canEditAssignments)
        } header: {
            Text("Current qualifications")
        }
    }

    @ViewBuilder
    private var myQualificationsQualSection: some View {
        Section {
            if operativeStore.qualifications.isEmpty {
                Text(
                    userStore.canManageOrganisationQualifications()
                        ? "No qualification templates yet. Tap Add qualifications, then Add, to create one for the organisation."
                        : "No qualifications have been set up for your organisation yet. Ask a manager or admin to add qualification templates."
                )
                .foregroundStyle(.secondary)
            } else if selectedQualifications.isEmpty {
                Text("You have not added any qualifications yet. Tap Add qualifications to pick from your organisation list, then set expiry dates and certificates below.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(filteredSelectedQualifications) { qualification in
                    qualificationRow(qualification)
                }
            }

            Button {
                showingAssignQualificationsPicker = true
            } label: {
                Label("Add qualifications", systemImage: "plus.circle.fill")
            }
            .accessibilityIdentifier("operativeQualificationsEditor.add3")
            .buttonStyle(.borderless)
            .disabled(!canEditAssignments)
        } header: {
            Text("My qualifications")
        }
    }

    private var sortedSelectedQualifications: [Qualification] {
        selectedQualifications.sorted(by: { $0.name < $1.name })
    }

    // MARK: - Row

    @ViewBuilder
    private func qualificationRow(_ qualification: Qualification) -> some View {
        let isSelected = selectedQualifications.contains(qualification)
        // Nil = the shared rules did not answer: the expiry controls are not shown (never "No" for a stored date).
        let expiryLookup = PersonQualifications.expiryLookup(qualificationId: qualification.id, expiryDates: qualificationExpiryDates)
        let shownExpiry = expiryLookup?.date
        let hasExpiry = shownExpiry != nil

        VStack(alignment: .leading, spacing: 10) {
            HStack {
                PPIconTile(symbol: "graduationcap.fill", family: .people, size: PPMetrics.menuIcon)
                Text(qualification.name)
                    .font(.body)
                    .fontWeight(.semibold)
                Spacer()
                Button {
                    guard canEditAssignments else { return }
                    toggleQualification(qualification)
                } label: {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(isSelected ? PPColor.brand : Color.secondary)
                }
                .accessibilityIdentifier("operativeQualificationsEditor.qualificationRow")
                .buttonStyle(.borderless)
                .disabled(!canEditAssignments)
                .accessibilityLabel(isSelected ? "Remove qualification" : "Keep qualification")
            }

            if isSelected, expiryLookup == nil {
                Text(PersonQualifications.unavailableMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("operativeQualificationsEditor.expiryUnavailable")
            } else if isSelected {
                HStack {
                    Text("Expiry date")
                        .font(.subheadline)
                    Spacer()
                    Picker("Expiry date", selection: Binding(
                        get: { hasExpiry },
                        set: { enabled in
                            if enabled {
                                if displayedExpiry(for: qualification.id) == nil {
                                    _ = setExpiry(Date(), for: qualification.id)
                                }
                            } else {
                                _ = setExpiry(nil, for: qualification.id)
                            }
                        }
                    )) {
                        Text("No").tag(false)
                        Text("Yes").tag(true)
                    }
                    .accessibilityIdentifier("operativeQualificationsEditor.expiryDate")
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 140)
                    .disabled(!canEditAssignments)
                }

                if let expiry = shownExpiry {
                    DatePicker(
                        "Expires",
                        selection: Binding(
                            get: { expiry },
                            set: { _ = setExpiry($0, for: qualification.id) }
                        ),
                        displayedComponents: .date
                    )
                        .closesCalendarOnDayPick(expiry)
                    // A business date: the organisation's calendar and zone, never the phone's (RULEBOOK §1).
                    .environment(\.calendar, OrganizationRulebookContext.calendar)
                    .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                    .accessibilityIdentifier("operativeQualificationsEditor.expires")
                    .disabled(!canEditAssignments)
                }

                Button("Upload Certificate") {
                    pendingUploadQualificationId = qualification.id
                    showingCertificateImporter = true
                }
                .accessibilityIdentifier("operativeQualificationsEditor.uploadCertificate")
                .buttonStyle(.borderless)
                .font(.caption)
                .disabled(!canEditAssignments)

                Text(Self.certificateHint)
                    .font(.caption2)
                    .foregroundColor(.secondary)

                if let pendingFile = certificateUploadTargets[qualification.id] {
                    Text("Ready to upload: \(pendingFile.lastPathComponent)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("Tap Save to store this certificate on your qualifications.")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else if let existingURLString = certificateURL(for: qualification.id),
                          !existingURLString.isEmpty {
                    HStack(spacing: 12) {
                        Text("Certificate uploaded")
                            .font(.caption)
                            .foregroundColor(.green)
                        // RULEBOOK 1.50.0 §24 `safeExternalUrl`: only an https link is opened.
                        if let url = CanonicalBusinessEngine.safeExternalURL(existingURLString) {
                            Button("View certificate") {
                                certificateViewerURL = IdentifiableURL(url)
                            }
                            .accessibilityIdentifier("operativeQualificationsEditor.viewCertificate")
                            .buttonStyle(.borderless)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                            .contextMenu {
                                // Someone else's certificate only; My Qualifications is the viewer's own.
                                if !isMyQualifications {
                                    FileReportMenuButton(
                                        target: FileReportTarget(
                                            surface: "qualification_certificate",
                                            parentId: operative.id.uuidString,
                                            fileRef: existingURLString
                                        ),
                                        presented: $reportTarget
                                    )
                                }
                            }
                        }
                    }
                } else {
                    Text("No certificate uploaded")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                if certificateURL(for: qualification.id) != nil || certificateUploadTargets[qualification.id] != nil {
                    Button("Remove Certificate") {
                        qualificationCertificateURLs.removeValue(forKey: qualification.id)
                        certificateUploadTargets.removeValue(forKey: qualification.id)
                    }
                    .accessibilityIdentifier("operativeQualificationsEditor.removeCertificate")
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundColor(.red)
                    .disabled(!canEditAssignments)
                }
            }
        }
        .padding(.vertical, 4)
    }

    // MARK: - Actions

    private func toggleQualification(_ qualification: Qualification) {
        if selectedQualifications.contains(qualification) {
            selectedQualifications.remove(qualification)
            _ = setExpiry(nil, for: qualification.id)
            qualificationCertificateURLs.removeValue(forKey: qualification.id)
            certificateUploadTargets.removeValue(forKey: qualification.id)
        } else {
            selectedQualifications.insert(qualification)
        }
    }

    /// The expiry shown for a qualification (`qualificationExpiryDate`: the exact key, else another spelling). Nil
    /// for no expiry and when the rules did not answer (the row then hides the controls, see `qualificationRow`).
    private func displayedExpiry(for qualificationId: String) -> Date? {
        PersonQualifications.expiryLookup(qualificationId: qualificationId, expiryDates: qualificationExpiryDates)?.date
    }

    /// Sets (or, with nil, clears) one qualification's expiry on the organisation day (`withQualificationExpiry`).
    /// False when the rules did not answer: nothing changes and the editor says so.
    @discardableResult
    private func setExpiry(_ date: Date?, for qualificationId: String) -> Bool {
        guard let next = PersonQualifications.settingExpiry(date, qualificationId: qualificationId, in: qualificationExpiryDates) else {
            errorMessage = PersonQualifications.unavailableMessage
            return false
        }
        qualificationExpiryDates = next
        return true
    }

    private func revertToBaseline() {
        selectedQualifications = baselineQualifications
        qualificationExpiryDates = baselineExpiry
        qualificationCertificateURLs = baselineCerts
        certificateUploadTargets = [:]
        errorMessage = nil
    }

    private func syncBaselineFromWorkingState() {
        baselineQualifications = selectedQualifications
        baselineExpiry = qualificationExpiryDates
        baselineCerts = qualificationCertificateURLs
    }

    private func applyOperativeSnapshot(_ op: Operative) {
        selectedQualifications = op.qualifications
        qualificationExpiryDates = op.qualificationExpiryDates
        qualificationCertificateURLs = op.qualificationCertificateURLs
        certificateUploadTargets = [:]
        syncBaselineFromWorkingState()
    }

    /// FileImporter URLs are security-scoped; copy immediately so Save can still read the bytes.
    private static func copySecurityScopedCertificateToTemp(_ url: URL) throws -> URL {
        let didStart = url.startAccessingSecurityScopedResource()
        defer {
            if didStart {
                url.stopAccessingSecurityScopedResource()
            }
        }

        // RULEBOOK 1.50.0 §24: a certificate is a photo (JPEG, PNG, HEIC/HEIF, WebP) or a PDF. The rulebook reads the
        // name, size and first bytes (`uploadAllowed`); a photo is judged on 40 MB here and redrawn (a PNG stays PNG,
        // anything else becomes JPEG) before its 10 MB cap is checked.
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        if let size = attrs[.size] as? Int64,
           let message = StorageUploadPolicy.refusal(
               family: .qualificationCertificate,
               fileExtension: url.pathExtension,
               contentType: nil,
               byteCount: Int(size)
           ) {
            throw NSError(domain: "OperativeQualificationsEditor", code: 413, userInfo: [NSLocalizedDescriptionKey: message])
        }

        let data = try Data(contentsOf: url)
        let picked = CanonicalBusinessEngine.uploadAllowed(
            kind: StorageUploadPolicy.uploadKind(for: .qualificationCertificate),
            fileName: url.lastPathComponent,
            contentType: nil,
            sizeBytes: data.isEmpty ? 0 : 1,
            headBytes: data
        )
        guard picked.allowed else {
            throw NSError(
                domain: "OperativeQualificationsEditor",
                code: 415,
                userInfo: [NSLocalizedDescriptionKey: picked.message ?? CanonicalBusinessEngine.uploadNoAnswerMessage]
            )
        }
        let pickedExtension = url.pathExtension.lowercased()
        let fileName = pickedExtension.isEmpty ? "certificate" : "certificate.\(pickedExtension)"
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("qual-cert-\(UUID().uuidString)-\(fileName)")
        if FileManager.default.fileExists(atPath: tempURL.path) {
            try FileManager.default.removeItem(at: tempURL)
        }
        try data.write(to: tempURL, options: .atomic)
        return tempURL
    }

    @MainActor
    @discardableResult
    private func saveChanges(
        dismissAfterSave: Bool,
        mergeAdditions: (Set<Qualification>, [String: Date], [String: URL])?
    ) async -> Bool {
        guard canEditAssignments else { return false }
        // Online only (RULEBOOK §2 `qualifications.save`): refused while this phone knows it has no signal, before anything
        // changes, so what was typed and a picked certificate stay for the next Save. On a weak signal it waits as before.
        guard OfflinePolicy.isEnabled(.saveQualification, isOnline: smartCache.isOnline) else {
            errorMessage = OnlineOnlyActionError(actionId: OfflineAction.saveQualification.rawValue).localizedDescription
            return false
        }
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            errorMessage = "No organization loaded. Please retry."
            return false
        }

        let mergeRollback: (
            quals: Set<Qualification>,
            expiry: [String: Date],
            pending: [String: URL]
        )?
        if let mergeAdditions {
            let (added, newExpiries, newPending) = mergeAdditions
            mergeRollback = (selectedQualifications, qualificationExpiryDates, certificateUploadTargets)
            selectedQualifications.formUnion(added)
            for (id, date) in newExpiries where !setExpiry(date, for: id) {
                selectedQualifications = mergeRollback?.quals ?? selectedQualifications
                qualificationExpiryDates = mergeRollback?.expiry ?? qualificationExpiryDates
                certificateUploadTargets = mergeRollback?.pending ?? certificateUploadTargets
                return false
            }
            for (id, url) in newPending {
                certificateUploadTargets[id] = url
            }
        } else {
            mergeRollback = nil
        }

        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        let stored = operativeStore.allOperatives.first(where: { $0.id == operative.id }) ?? operative
        let editorExpiry = qualificationExpiryDates.filter { entry in
            selectedQualifications.contains(where: { $0.id == entry.key })
        }.mapValues { OrganizationRulebookContext.calendar.startOfDay(for: $0) }
        guard let assignment = OperativeQualificationPatch.mergedWrite(
            stored: OperativeQualificationPatch.Maps(
                qualifications: Array(stored.qualifications),
                expiryDates: stored.qualificationExpiryDates,
                certificateURLs: stored.qualificationCertificateURLs
            ),
            baselineIds: Set(baselineQualifications.map(\.id)),
            editor: OperativeQualificationPatch.Maps(
                qualifications: Array(selectedQualifications),
                expiryDates: editorExpiry,
                certificateURLs: qualificationCertificateURLs
            )
        ) else {
            errorMessage = "Could not save qualifications."
            if let mergeRollback {
                selectedQualifications = mergeRollback.quals
                qualificationExpiryDates = mergeRollback.expiry
                certificateUploadTargets = mergeRollback.pending
            }
            return false
        }

        let savedQualifications = OperativeQualificationPatch.qualifications(
            from: assignment.qualifications,
            preferring: Array(selectedQualifications) + Array(stored.qualifications)
        )
        // Review of #269: the maps change only by what the person changed in THIS editor (against what it loaded),
        // never by a comparison with the live stored row — another device's newer expiry or certificate, and an
        // expiry kept under another spelling of the id (#19), stay exactly as stored.
        let selectedIds = Set(selectedQualifications.map(\.id))
        let mapChanges = OperativeQualificationPatch.changes(
            baselineExpiry: baselineExpiry,
            editorExpiry: qualificationExpiryDates,
            selectedIds: selectedIds,
            baselineCertificates: baselineCerts,
            editorCertificates: qualificationCertificateURLs
        )
        let savedExpiry = mapChanges.applied(expiry: stored.qualificationExpiryDates)
        let savedCertificates = mapChanges.applied(certificates: stored.qualificationCertificateURLs)
        // The list is sent as what was added and removed, never whole: a save waiting for a signal must not undo what
        // somebody else changed meanwhile.
        let listChanges = OperativeQualificationPatch.listChanges(
            baselineIds: Set(baselineQualifications.map(\.id)),
            editor: Array(selectedQualifications),
            stored: Array(stored.qualifications)
        )
        let addedKeys = Set(listChanges.added.map { OperativeQualificationPatch.idKey($0.id) })
        let addedRows = assignment.qualifications.filter { addedKeys.contains(OperativeQualificationPatch.idKey($0.id)) }

        var updatedOperative = stored
        updatedOperative.qualifications = Set(savedQualifications)
        updatedOperative.qualificationExpiryDates = savedExpiry
        updatedOperative.qualificationCertificateURLs = savedCertificates
        updatedOperative.updatedAt = Date()
        /// The write is on this phone (sent, or queued until the server answers): show what was saved.
        func applySavedMaps() {
            operativeStore.replaceOperativeInMemory(updatedOperative)
            selectedQualifications = Set(savedQualifications)
            qualificationExpiryDates = savedExpiry
            qualificationCertificateURLs = savedCertificates
        }

        do {
            let backend = firebaseBackend
            let documentId = operative.documentId
            try await BoundedWait.run(seconds: Self.writeWaitSeconds) {
                try await backend.patchOperativeQualificationMaps(
                    operativeDocumentId: documentId,
                    organizationId: organizationId,
                    added: addedRows,
                    removedKeys: listChanges.removedKeys,
                    changes: mapChanges
                )
            }
        } catch is BoundedWait.TimedOut {
            // Issue #16 / review item 3: Firestore keeps the write on this phone and sends it when the server
            // answers. Show it as saved, keep any certificate still to upload for the next Save, and say so.
            applySavedMaps()
            syncBaselineFromWorkingState()
            errorMessage = Self.waitingForServerMessage
            return false
        } catch {
            errorMessage = "Could not save qualifications. \(error.localizedDescription)"
            if let mergeRollback {
                selectedQualifications = mergeRollback.quals
                qualificationExpiryDates = mergeRollback.expiry
                certificateUploadTargets = mergeRollback.pending
            }
            return false
        }

        applySavedMaps()

        if !certificateUploadTargets.isEmpty {
            var uploaded: [String: String] = [:]
            var uploadError: Error?
            do {
                for (qualificationId, fileURL) in certificateUploadTargets {
                    if let sent = sentCertificates[fileURL] {
                        uploaded[qualificationId] = sent
                        continue
                    }
                    let data = try Data(contentsOf: fileURL)
                    // RULEBOOK 1.50.0 §24: no type is assumed here; the bytes decide (`uploadAllowed`).
                    let uploadedURL = try await firebaseBackend.uploadQualificationDocument(
                        data: data,
                        organizationId: organizationId,
                        operativeId: operative.documentId,
                        qualificationId: qualificationId,
                        fileName: fileURL.lastPathComponent,
                        contentType: ""
                    )
                    sentCertificates[fileURL] = uploadedURL
                    uploaded[qualificationId] = uploadedURL
                }
            } catch {
                uploadError = error
            }
            /// The certificates still to send stay ready for the next Save.
            func uploadFailed(_ error: Error) async -> Bool {
                certificateUploadTargets = certificateUploadTargets.filter { uploaded[$0.key] == nil }
                errorMessage = "Upload failed for one of the certificates: \(error.localizedDescription)"
                syncBaselineFromWorkingState()
                await notificationService.refreshQualificationExpiryReminders()
                return false
            }
            if let uploadError, uploaded.isEmpty { return await uploadFailed(uploadError) }

            // Issue #16: a renewed certificate is set under its id and every OTHER spelling of that id is removed, so
            // View certificate shows the new file on both apps. Nothing else in the maps is touched. The old file
            // stays in Storage (each upload is a new object, §24).
            let certificateChanges = OperativeQualificationPatch.changes(
                baselineExpiry: [:],
                editorExpiry: [:],
                selectedIds: [],
                baselineCertificates: [:],
                editorCertificates: [:],
                uploaded: uploaded,
                knownCertificates: savedCertificates
            )
            let mergedURLs = certificateChanges.applied(certificates: savedCertificates)
            func applyCertificates() {
                updatedOperative.qualificationCertificateURLs = mergedURLs
                updatedOperative.updatedAt = Date()
                operativeStore.replaceOperativeInMemory(updatedOperative)
                qualificationCertificateURLs = mergedURLs
            }
            do {
                let backend = firebaseBackend
                let documentId = operative.documentId
                try await BoundedWait.run(seconds: Self.writeWaitSeconds) {
                    try await backend.patchOperativeQualificationMaps(
                        operativeDocumentId: documentId,
                        organizationId: organizationId,
                        added: [],
                        removedKeys: [],
                        changes: certificateChanges
                    )
                }
            } catch is BoundedWait.TimedOut {
                // The file is uploaded and the link is written on this phone; Firestore sends it when the server
                // answers. Show the new certificate, keep the screen open and say so — never "Saving…" for ever.
                applyCertificates()
                if let uploadError { return await uploadFailed(uploadError) }
                certificateUploadTargets = [:]
                syncBaselineFromWorkingState()
                errorMessage = Self.waitingForServerMessage
                return false
            } catch {
                errorMessage = "Could not save the certificate. \(error.localizedDescription)"
                syncBaselineFromWorkingState()
                return false
            }
            applyCertificates()
            if let uploadError { return await uploadFailed(uploadError) }
        }

        certificateUploadTargets = [:]
        syncBaselineFromWorkingState()
        await notificationService.refreshQualificationExpiryReminders()

        if dismissAfterSave {
            dismiss()
        }
        return true
    }

    private func certificateURL(for qualificationId: String) -> String? {
        CanonicalBusinessEngine.qualificationCertificateUrl(
            urls: qualificationCertificateURLs,
            qualificationId: qualificationId
        )
    }
}
