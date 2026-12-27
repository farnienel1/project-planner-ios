//
//  CompanyDetailsEditView.swift
//  Project Planner
//

import SwiftUI
import CoreLocation
import PhotosUI
import UniformTypeIdentifiers

struct CompanyDetailsEditView: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject private var smartCache: SmartCacheService
    @Environment(\.dismiss) private var dismiss
    
    @State private var organizationName = ""
    @State private var documentAbbreviation = ""
    @State private var showAbbreviationLimitToast = false
    @State private var hasOfficeAddress = true
    @State private var officeAddressLine1 = ""
    @State private var officeAddressLine2 = ""
    @State private var officeCity = ""
    @State private var officeCounty = ""
    @State private var officePostcode = ""
    @State private var countryCode = "GB"
    /// Bank-holiday region for the chosen country (`bankHolidayRegionsForCountry`, rulebook §4.1).
    @State private var bankHolidayRegionId = ""
    @State private var selectedLogoItem: PhotosPickerItem?
    @State private var selectedLogoImage: UIImage?
    @State private var selectedLogoPDFData: Data?
    @State private var showingLogoPDFPicker = false
    
    @State private var isSaving = false
    @State private var errorMessage: String?
    @State private var successMessage: String?
    @State private var logoRemoved = false
    @State private var showingLeaveConfirm = false
    @State private var baselineName = ""
    @State private var baselineAbbreviation = ""
    @State private var baselineHasOffice = true
    @State private var baselineLine1 = ""
    @State private var baselineLine2 = ""
    @State private var baselineCity = ""
    @State private var baselineCounty = ""
    @State private var baselinePostcode = ""
    @State private var baselineCountry = "GB"
    @State private var baselineRegionId = ""
    @State private var didLoad = false
    /// True once the company details have not arrived within `CompanyDetailsLoadTimeout.seconds` (no saved copy, weak
    /// signal): the overlay says so and offers Retry instead of loading forever.
    @State private var loadTimedOut = false
    /// Bumped by Retry so the wait starts again.
    @State private var loadAttempt = 0

    private var isDirty: Bool {
        organizationName != baselineName
            || documentAbbreviation != baselineAbbreviation
            || hasOfficeAddress != baselineHasOffice
            || officeAddressLine1 != baselineLine1
            || officeAddressLine2 != baselineLine2
            || officeCity != baselineCity
            || officeCounty != baselineCounty
            || officePostcode != baselinePostcode
            || countryCode != baselineCountry
            || bankHolidayRegionId != baselineRegionId
            || logoRemoved
            || selectedLogoImage != nil
            || selectedLogoPDFData != nil
    }
    
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsHubChrome.sectionTitle("Company name")
                    SettingsHubChrome.card {
                        TextField("Organisation name", text: $organizationName)
                            .accessibilityIdentifier("companyDetailsEdit.organisationName")
                            .font(.subheadline.weight(.medium))
                            .padding(.vertical, 12)
                    }

                    SettingsHubChrome.sectionTitle("Abbreviation for site audits and toolbox talks")
                    SettingsHubChrome.card {
                        // Starts from the stored abbreviation, or blank. The initials worked out from the name are only
                        // a hint here; they are never written (before 24 Nov the form was pre-filled with them, so a
                        // save overwrote the real abbreviation, e.g. "RAC" with "RM").
                        TextField(abbreviationPlaceholder, text: $documentAbbreviation)
                            .accessibilityIdentifier("companyDetailsEdit.eGRM")
                            .font(.subheadline.weight(.medium))
                            .textInputAutocapitalization(.characters)
                            .disableAutocorrection(true)
                            .padding(.vertical, 12)
                            .onChange(of: documentAbbreviation) { _, newValue in
                                handleAbbreviationTyping(newValue)
                            }
                    }
                    SettingsHubChrome.footer("Shown on site audit and toolbox talk headers. Maximum 3 characters.")

                    SettingsHubChrome.sectionTitle("Office & country")
                    SettingsHubChrome.card {
                        Toggle("Organisation has an office address", isOn: $hasOfficeAddress)
                            .accessibilityIdentifier("companyDetailsEdit.organisationHasAnOfficeAddress")
                            .font(.subheadline.weight(.medium))
                            .tint(PPColor.brand)
                            .padding(.vertical, 11)
                        SettingsHubChrome.divider()
                        Picker("Country", selection: $countryCode) {
                            // RULEBOOK 1.13.0 §4.1 `launchCountryOptions`: GB and IE, plus a stored other country.
                            ForEach(countryOptions, id: \.code) { country in
                                Text(country.title).tag(country.code)
                            }
                        }
                        .accessibilityIdentifier("companyDetailsEdit.country")
                        .font(.subheadline.weight(.medium))
                        .tint(PPColor.brand)
                        .padding(.vertical, 11)
                        .onChange(of: countryCode) { _, newCountry in
                            countryChanged(to: newCountry)
                        }
                        SettingsHubChrome.divider()
                        if regionChoices.isEmpty {
                            Text("No bank-holiday calendar is listed for this country.")
                                .font(.footnote)
                                .foregroundStyle(Color.secondary)
                                .padding(.vertical, 11)
                        } else {
                            Picker("Bank holiday region", selection: $bankHolidayRegionId) {
                                if !regionIsListed {
                                    Text("Choose…").tag(bankHolidayRegionId)
                                }
                                ForEach(regionChoices) { region in
                                    Text(region.title).tag(region.id)
                                }
                            }
                            .accessibilityIdentifier("companyDetailsEdit.bankHolidayRegion")
                            .font(.subheadline.weight(.medium))
                            .tint(PPColor.brand)
                            .padding(.vertical, 11)
                        }
                        if regionPrompt.required {
                            Text(regionPrompt.message)
                                .font(.footnote)
                                .foregroundStyle(regionBlocksSave ? PPColor.danger : Color.secondary)
                                .padding(.bottom, 11)
                        }
                        if hasOfficeAddress {
                            SettingsHubChrome.divider()
                            TextField("Office address line 1", text: $officeAddressLine1)
                                .accessibilityIdentifier("companyDetailsEdit.officeAddressLine1")
                                .font(.subheadline.weight(.medium))
                                .padding(.vertical, 11)
                            SettingsHubChrome.divider()
                            TextField("Address line 2 (optional)", text: $officeAddressLine2)
                                .accessibilityIdentifier("companyDetailsEdit.officeAddressLine2")
                                .font(.subheadline.weight(.medium))
                                .padding(.vertical, 11)
                            SettingsHubChrome.divider()
                            TextField("City / town", text: $officeCity)
                                .accessibilityIdentifier("companyDetailsEdit.cityTown")
                                .font(.subheadline.weight(.medium))
                                .padding(.vertical, 11)
                            SettingsHubChrome.divider()
                            TextField("County (optional)", text: $officeCounty)
                                .accessibilityIdentifier("companyDetailsEdit.county")
                                .font(.subheadline.weight(.medium))
                                .padding(.vertical, 11)
                            SettingsHubChrome.divider()
                            TextField("Postcode (optional)", text: Binding(
                                get: { officePostcode },
                                set: { officePostcode = UKPostcodeText.inputValue($0) }
                            ))
                                .accessibilityIdentifier("companyDetailsEdit.postcodeOptional")
                                .textInputAutocapitalization(.characters)
                                .autocorrectionDisabled()
                                .keyboardType(.asciiCapable)
                                .textContentType(.postalCode)
                                .font(.subheadline.weight(.medium))
                                .padding(.vertical, 11)
                        } else {
                            SettingsHubChrome.divider()
                            Text(CanonicalBusinessEngine.companyMapDefaultText(countryCode))
                                .font(.footnote)
                                .foregroundStyle(Color.secondary)
                                .padding(.vertical, 11)
                        }
                    }
                    SettingsHubChrome.footer("Country is always required. Changing it asks for that country's bank holidays (also under Organisation → Annual leave); leave already booked is not recounted. If there is no office address, the site map centres on the capital (London for the UK).")

                    SettingsHubChrome.sectionTitle("Company logo")
                    SettingsHubChrome.card {
                        HStack(spacing: 12) {
                            Group {
                                if let selectedLogoImage {
                                    Image(uiImage: selectedLogoImage)
                                        .resizable()
                                        .scaledToFit()
                                } else if selectedLogoPDFData != nil {
                                    Image(systemName: "doc.fill")
                                        .font(.title2)
                                        .foregroundStyle(PPColor.brand)
                                } else if !logoRemoved,
                                          let logoURL = firebaseBackend.currentOrganization?.companyLogoURL,
                                          let url = CanonicalBusinessEngine.safeExternalURL(logoURL) {
                                    if CompanyLogoPreviewKind.isPDF(url) {
                                        CompanyLogoPreviewLabel(systemImage: "doc.fill", text: "PDF logo", tint: PPColor.brand)
                                    } else {
                                        AsyncImage(url: url) { phase in
                                            switch phase {
                                            case .success(let image):
                                                image.resizable().scaledToFit()
                                                    .accessibilityLabel("Company logo")
                                            case .failure:
                                                CompanyLogoPreviewLabel(
                                                    systemImage: "exclamationmark.triangle.fill",
                                                    text: "Couldn't load",
                                                    tint: PPColor.danger
                                                )
                                            default:
                                                ProgressView()
                                            }
                                        }
                                    }
                                } else {
                                    Image(systemName: "photo")
                                        .font(.title2)
                                        .foregroundStyle(Color.secondary)
                                }
                            }
                            .frame(width: 72, height: 72)
                            .background(PPColor.page)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                            VStack(alignment: .leading, spacing: 8) {
                                PhotosPicker(selection: $selectedLogoItem, matching: .images) {
                                    Text("Upload logo (JPEG)")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.white)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 8)
                                        .background(PPColor.brand)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                                    .accessibilityIdentifier("companyDetailsEdit.uploadLogoJPEG")
                                Button("Upload PDF") {
                                    showingLogoPDFPicker = true
                                }
                                .accessibilityIdentifier("companyDetailsEdit.uploadLogoPDF")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(PPColor.brand)
                                Button("Remove logo", role: .destructive) {
                                    selectedLogoImage = nil
                                    selectedLogoItem = nil
                                    selectedLogoPDFData = nil
                                    logoRemoved = true
                                }
                                .accessibilityIdentifier("companyDetailsEdit.removeLogo")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(PPColor.danger)
                            }
                        }
                        .padding(.vertical, 12)
                    }
                    SettingsHubChrome.footer("Image or PDF, up to 5 MB. Shown on Home and Site Audit report header.")

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(PPColor.danger)
                            .padding(.horizontal, 4)
                            .padding(.bottom, 8)
                    }
                    if let successMessage {
                        Text(successMessage)
                            .font(.footnote)
                            .foregroundStyle(ProjectWorksRevampColors.activeGreen)
                            .padding(.horizontal, 4)
                            .padding(.bottom, 8)
                    }
                }
                .padding(16)
            }
            .disabled(!didLoad)
            .overlay {
                if !didLoad {
                    VStack(spacing: 10) {
                        if loadTimedOut {
                            Image(systemName: "wifi.exclamationmark")
                                .font(.title3)
                                .foregroundStyle(PPColor.danger)
                                .accessibilityHidden(true)
                            Text(CompanyDetailsLoadTimeout.message)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.primary)
                                .multilineTextAlignment(.center)
                            Button("Retry") {
                                loadTimedOut = false
                                firebaseBackend.ensureOrganizationDocumentListener()
                                loadAttempt += 1
                            }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("companyDetailsEdit.retry")
                        } else {
                            ProgressView()
                            Text("Loading company details…")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    .padding(20)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("companyDetailsEdit.loading")
                }
            }
            .background(PPColor.page.ignoresSafeArea())
            .overlay(alignment: .top) {
                if showAbbreviationLimitToast {
                    Text("Only 3 characters for the abbreviation")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(PPColor.navy.opacity(0.94))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .padding(.top, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.18), value: showAbbreviationLimitToast)
            .navigationTitle("Company details")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .interactiveDismissDisabled(isDirty)
            .safeAreaInset(edge: .bottom) {
                // Save stays off until a region from the new country is chosen (`companyDetailsRegionPrompt`).
                // ...and until the company details have been read (never saved from a stub's blank fields).
                SettingsStickySaveBar(isDirty: isDirty && !regionBlocksSave && didLoad, isSaving: isSaving, isOnline: smartCache.isOnline) {
                    Task { await save() }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { requestLeave() }
                        .accessibilityIdentifier("companyDetailsEdit.cancel")
                        .font(.body.weight(.semibold))
                        .tint(.white)
                }
            }
            .alert("Unsaved changes", isPresented: $showingLeaveConfirm) {
                Button("Cancel", role: .cancel) {}
                    .accessibilityIdentifier("companyDetailsEdit.stay")
                Button("Continue") {
                    applyOrganizationToForm()
                    dismiss()
                }
                .accessibilityIdentifier("companyDetailsEdit.continue")
            } message: {
                Text("You have changes that have not been saved. Leave this page and discard them?")
            }
            .onAppear {
                loadFormIfDetailsAreKnown()
                if !didLoad { firebaseBackend.ensureOrganizationDocumentListener() }
            }
            .task(id: loadAttempt) {
                guard !didLoad else { return }
                try? await Task.sleep(nanoseconds: CompanyDetailsLoadTimeout.nanoseconds)
                guard !Task.isCancelled, !didLoad else { return }
                loadTimedOut = true
            }
            .onChange(of: serverCompanyDetailsFingerprint) { _, _ in
                guard didLoad else {
                    loadFormIfDetailsAreKnown()
                    return
                }
                // §4: keep an unsaved draft; follow the server only while nothing has been changed here.
                guard !isSaving, !isDirty else { return }
                applyOrganizationToForm()
            }
            .fileImporter(
                isPresented: $showingLogoPDFPicker,
                allowedContentTypes: [.pdf],
                allowsMultipleSelection: false
            ) { result in
                guard case .success(let urls) = result, let url = urls.first else { return }
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                guard let data = try? Data(contentsOf: url) else {
                    errorMessage = "Could not read that PDF."
                    return
                }
                if let message = StorageUploadPolicy.refusal(
                    family: .companyLogo,
                    fileExtension: "pdf",
                    contentType: "application/pdf",
                    byteCount: data.count
                ) {
                    errorMessage = message
                    return
                }
                selectedLogoPDFData = data
                selectedLogoImage = nil
                selectedLogoItem = nil
                logoRemoved = false
            }
            .onChange(of: selectedLogoItem) { _, newItem in
                guard let newItem else { return }
                Task {
                    guard let data = try? await newItem.loadTransferable(type: Data.self) else { return }
                    // RULEBOOK 1.50.0 §24: a photo over 40 MB / 50 MP is refused before it is decoded.
                    if let refusal = StorageUploadPolicy.photoPrepareRefusal(data: data) {
                        await MainActor.run { errorMessage = refusal }
                        return
                    }
                    if let image = UIImage(data: data) {
                        await MainActor.run {
                            selectedLogoImage = resizedLogoImage(image)
                            selectedLogoPDFData = nil
                            logoRemoved = false
                        }
                    }
                }
            }
        }
    }
    
    /// Company fields of the live organisation, so a web save refreshes an untouched form.
    private var serverCompanyDetailsFingerprint: String {
        guard let org = firebaseBackend.currentOrganization else { return "" }
        return [
            org.firestoreDocumentId, org.name, org.documentAbbreviation ?? "", org.countryCode,
            org.officeAddressLine1 ?? "", org.officeAddressLine2 ?? "", org.officeCity ?? "",
            org.officeCounty ?? "", org.officePostcode ?? "", org.companyLogoURL ?? "",
            org.settings.bankHolidayRegionId ?? "", org.companyDetailsLoaded ? "loaded" : "stub",
        ].joined(separator: "\u{1F}")
    }

    /// `launchCountryOptions(storedCountryCode)` for the saved country (the picker never loses it).
    private var countryOptions: [RulebookCountryOption] {
        let stored = firebaseBackend.currentOrganization?.countryCode
        return CanonicalBusinessEngine.launchCountryOptions(storedCountryCode: stored)
            ?? CountryCapitalDirectory.supported.map { RulebookCountryOption(code: $0.code, title: $0.name) }
    }

    /// `bankHolidayRegionsForCountry(countryCode)`: only the chosen country's regions.
    private var regionChoices: [BankHolidayRegion] {
        CanonicalBusinessEngine.bankHolidayRegionsForCountry(countryCode)
    }

    private var regionIsListed: Bool {
        regionChoices.contains { $0.id == bankHolidayRegionId }
    }

    /// `companyDetailsRegionPrompt(saved, { countryCode })`: the saved country and region are the live organisation's.
    private var regionPrompt: CompanyDetailsRegionPrompt {
        guard let org = firebaseBackend.currentOrganization else { return .notRequired }
        return CanonicalBusinessEngine.companyDetailsRegionPrompt(
            previousCountryCode: org.countryCode,
            previousBankHolidayRegionId: org.settings.bankHolidayRegionId,
            countryCode: countryCode
        )
    }

    /// Required prompt and no listed region picked.
    private var regionBlocksSave: Bool {
        regionPrompt.blocksSave(regionId: bankHolidayRegionId)
    }

    /// Back to the saved country restores the saved region; another country keeps a region that belongs to it,
    /// otherwise pre-selects that country's default (`defaultBankHolidayRegionForCountry`).
    private func countryChanged(to newCountry: String) {
        guard didLoad else { return }
        if newCountry == baselineCountry {
            bankHolidayRegionId = baselineRegionId
            return
        }
        guard !regionIsListed else { return }
        bankHolidayRegionId = CanonicalBusinessEngine.defaultBankHolidayRegionForCountry(newCountry) ?? ""
    }

    /// `companyDetailsValidationError` (rulebook). Nil when the form can be saved.
    private var validationError: String? {
        let org = firebaseBackend.currentOrganization
        return CanonicalBusinessEngine.companyDetailsValidationError(
            CanonicalBusinessEngine.companyDetailsInput(
                name: organizationName,
                hasOfficeAddress: hasOfficeAddress,
                officeAddressLine1: officeAddressLine1,
                officeAddressLine2: officeAddressLine2,
                officeCity: officeCity,
                officeCounty: officeCounty,
                officePostcode: officePostcode,
                countryCode: countryCode,
                documentAbbreviation: documentAbbreviation,
                defaultLatitude: nil,
                defaultLongitude: nil,
                bankHolidayRegionId: CanonicalBusinessEngine.normalizeBankHolidayRegionId(bankHolidayRegionId),
                previousCountryCode: org?.countryCode,
                previousBankHolidayRegionId: org?.settings.bankHolidayRegionId
            )
        )
    }
    
    private func requestLeave() {
        if isDirty {
            showingLeaveConfirm = true
        } else {
            dismiss()
        }
    }

    /// Hint in the empty abbreviation field: the initials the badges show when none is stored. Never saved.
    private var abbreviationPlaceholder: String {
        "e.g. " + OrganizationDocumentAbbreviation.display(
            abbreviation: nil,
            organizationName: firebaseBackend.currentOrganization?.name
        )
    }

    /// Fills the form once the company details are known (read from the server, or this device's saved copy).
    private func loadFormIfDetailsAreKnown() {
        guard !didLoad, firebaseBackend.currentOrganization?.companyDetailsLoaded == true else { return }
        applyOrganizationToForm()
        didLoad = true
        loadTimedOut = false
    }

    private func applyOrganizationToForm() {
        guard let org = firebaseBackend.currentOrganization else { return }
        organizationName = firebaseBackend.organizationNameForEditing(org)
        documentAbbreviation = CompanyDetailsFormSeed.abbreviation(stored: org.documentAbbreviation)
        countryCode = org.countryCode.uppercased()
        let storedRegion = org.settings.bankHolidayRegionId
        bankHolidayRegionId = CanonicalBusinessEngine.normalizeBankHolidayRegionId(storedRegion)
            ?? CanonicalBusinessEngine.defaultBankHolidayRegionForCountry(countryCode)
            ?? ""
        if let line1 = org.officeAddressLine1, !line1.isEmpty,
           let city = org.officeCity, !city.isEmpty {
            hasOfficeAddress = true
            officeAddressLine1 = line1
            officeAddressLine2 = org.officeAddressLine2 ?? ""
            officeCity = city
            officeCounty = org.officeCounty ?? ""
            officePostcode = org.officePostcode ?? ""
        } else {
            hasOfficeAddress = false
            officeAddressLine1 = ""
            officeAddressLine2 = ""
            officeCity = ""
            officeCounty = ""
            officePostcode = org.officePostcode ?? ""
        }
        selectedLogoImage = nil
        selectedLogoItem = nil
        selectedLogoPDFData = nil
        logoRemoved = false
        captureBaseline()
    }

    private func captureBaseline() {
        baselineName = organizationName
        baselineAbbreviation = documentAbbreviation
        baselineHasOffice = hasOfficeAddress
        baselineLine1 = officeAddressLine1
        baselineLine2 = officeAddressLine2
        baselineCity = officeCity
        baselineCounty = officeCounty
        baselinePostcode = officePostcode
        baselineCountry = countryCode
        baselineRegionId = bankHolidayRegionId
    }
    
    /// RULEBOOK 1.184.0 §4.1 (P111): where the company's map opens. The whole office address is looked up
    /// (`companyMapCentreQuery`); without one, or when it is not found, the capital of the country (`companyMapCentre`).
    /// RULEBOOK 1.184.0 §4.1 `companyMapCentreStays`: nil (nothing looked up, nothing written) while the address and the
    /// country are the ones stored.
    private func resolveMapCenter() async -> CLLocationCoordinate2D? {
        let details: [String: Any] = [
            "hasOfficeAddress": hasOfficeAddress,
            "officeAddressLine1": officeAddressLine1,
            "officeAddressLine2": officeAddressLine2,
            "officeCity": officeCity,
            "officeCounty": officeCounty,
            "officePostcode": officePostcode,
            "countryCode": countryCode,
        ]
        if CanonicalBusinessEngine.companyMapCentreStays(details: details, stored: firebaseBackend.currentOrganization) == true {
            return nil
        }
        var found: CLLocationCoordinate2D?
        if let query = CanonicalBusinessEngine.companyMapCentreQuery(
            hasOfficeAddress: hasOfficeAddress,
            officeAddressLine1: officeAddressLine1,
            officeAddressLine2: officeAddressLine2,
            officeCity: officeCity,
            officeCounty: officeCounty,
            officePostcode: officePostcode
        ) {
            found = await GeocodingCacheService.shared.coordinate(for: query)
        }
        return CanonicalBusinessEngine.companyMapCentre(geocoded: found, countryCode: countryCode)
    }
    
    private func save() async {
        if let validationError {
            errorMessage = validationError
            return
        }
        isSaving = true
        errorMessage = nil
        successMessage = nil
        let mapCenter = await resolveMapCenter()
        let regionToSave = CanonicalBusinessEngine.normalizeBankHolidayRegionId(bankHolidayRegionId)
        // The form as it was opened: what a colleague saved meanwhile stays (`settingsWithMyChanges`).
        let opened = CompanyDetailsForm(
            fields: CompanyDetailsForm.Fields(
                name: baselineName,
                hasOfficeAddress: baselineHasOffice,
                documentAbbreviation: baselineAbbreviation,
                officeAddressLine1: baselineHasOffice ? baselineLine1 : "",
                officeAddressLine2: baselineHasOffice ? baselineLine2 : "",
                officeCity: baselineHasOffice ? baselineCity : "",
                officeCounty: baselineHasOffice ? baselineCounty : "",
                officePostcode: baselineHasOffice ? baselinePostcode : ""
            ),
            countryCode: baselineCountry,
            bankHolidayRegionId: CanonicalBusinessEngine.normalizeBankHolidayRegionId(baselineRegionId)
        )
        let regionChanged = bankHolidayRegionId != baselineRegionId || countryCode != baselineCountry
        do {
            try await firebaseBackend.updateOrganizationCompanyDetails(
                name: organizationName,
                hasOfficeAddress: hasOfficeAddress,
                officeAddressLine1: hasOfficeAddress ? officeAddressLine1 : nil,
                officeAddressLine2: hasOfficeAddress ? officeAddressLine2 : nil,
                officeCity: hasOfficeAddress ? officeCity : nil,
                officeCounty: hasOfficeAddress ? officeCounty : nil,
                officePostcode: hasOfficeAddress ? officePostcode : nil,
                countryCode: countryCode,
                defaultLatitude: mapCenter?.latitude,
                defaultLongitude: mapCenter?.longitude,
                documentAbbreviation: documentAbbreviation,
                bankHolidayRegionId: regionToSave,
                opened: opened
            )
            if regionChanged,
               let region = CanonicalBusinessEngine.resolvedBankHolidayRegion(for: firebaseBackend.currentOrganization) {
                Task {
                    BankHolidayService.shared.invalidateCache(for: region.id)
                    await BankHolidayService.shared.ensureLoaded(region: region, forceRefresh: true)
                }
            }
            if logoRemoved, selectedLogoImage == nil, selectedLogoPDFData == nil {
                try await firebaseBackend.updateOrganizationCompanyLogoURL(nil)
            }
            if let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId {
                if let selectedLogoPDFData {
                    let logoURL = try await firebaseBackend.uploadOrganizationLogoFile(
                        selectedLogoPDFData,
                        fileName: "logo.pdf",
                        organizationId: orgId
                    )
                    try await firebaseBackend.updateOrganizationCompanyLogoURL(logoURL)
                } else if let selectedLogoImage {
                    let logoURL = try await firebaseBackend.uploadOrganizationLogo(selectedLogoImage, organizationId: orgId)
                    try await firebaseBackend.updateOrganizationCompanyLogoURL(logoURL)
                }
            }
            await MainActor.run {
                isSaving = false
                successMessage = "Saved."
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    dismiss()
                }
                Feedback.saved(true)
            }
        } catch {
            await MainActor.run {
                isSaving = false
                errorMessage = error.localizedDescription
                Feedback.saved(false)
            }
        }
    }

    private func handleAbbreviationTyping(_ newValue: String) {
        let cleaned = OrganizationDocumentAbbreviation.normalizeForTyping(newValue)
        if cleaned.count > OrganizationDocumentAbbreviation.maxLength {
            documentAbbreviation = String(cleaned.prefix(OrganizationDocumentAbbreviation.maxLength))
            showAbbreviationLimitToast = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 1_400_000_000)
                showAbbreviationLimitToast = false
            }
        } else if cleaned != newValue {
            documentAbbreviation = cleaned
        }
    }

    private func resizedLogoImage(_ image: UIImage) -> UIImage {
        let targetWidth: CGFloat = 900
        guard image.size.width > targetWidth else { return image }
        let scale = targetWidth / image.size.width
        let newSize = CGSize(width: targetWidth, height: image.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: newSize)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}

/// What the Company details form starts from. Pure, so it is tested.
enum CompanyDetailsFormSeed {
    /// The stored abbreviation (normalised), else blank — never initials worked out from the name.
    static func abbreviation(stored: String?) -> String {
        OrganizationDocumentAbbreviation.normalized(stored) ?? ""
    }
}

/// Company details with nothing saved on this phone and no server answer yet (review of #284).
enum CompanyDetailsLoadTimeout {
    static let seconds: TimeInterval = 10
    static var nanoseconds: UInt64 { UInt64(seconds * 1_000_000_000) }
    static let message = "Couldn't load company details — check your signal"
}

/// How the saved company logo is previewed.
enum CompanyLogoPreviewKind {
    /// A logo stored as a PDF (its path ends `.pdf`, query ignored) cannot be drawn by `AsyncImage`.
    static func isPDF(_ url: URL) -> Bool {
        let path = (URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? url.path).lowercased()
        let decoded = path.removingPercentEncoding ?? path
        return decoded.hasSuffix(".pdf")
    }
}

/// Icon over a short caption inside the 72pt logo square.
private struct CompanyLogoPreviewLabel: View {
    let systemImage: String
    let text: String
    let tint: Color

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color.primary)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
        }
        .padding(4)
        .accessibilityElement(children: .combine)
    }
}
