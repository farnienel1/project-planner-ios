//
//  MaterialsCatalogueFlow.swift
//  Project Planner
//

import SwiftUI
import FirebaseFirestore
import UniformTypeIdentifiers
import FirebaseAuth
import UIKit

struct MaterialCatalogueRootView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @StateObject private var store = MaterialCatalogStore()

    @State private var searchText = ""
    @State private var showingAdd = false
    @State private var showingBulkImport = false
    @State private var selectedItem: MaterialCatalogItem?
    @State private var editItem: MaterialCatalogItem?
    @State private var saveError: String?
    @State private var deleteError: String?
    @State private var expandedCategories: Set<String> = []
    @State private var categoryGroups: [CategoryGroup] = []

    private struct CategoryGroup: Identifiable {
        let id: String
        let category: String
        let items: [MaterialCatalogItem]
    }

    private var categories: [String] {
        let names = Set(store.items.map { normalizedCategory($0.category) })
        return names.sorted()
    }

    private var catalogueQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isSearchingCatalogue: Bool { !catalogueQuery.isEmpty }

    private var filteredItems: [MaterialCatalogItem] {
        guard isSearchingCatalogue else { return store.items }
        return store.search(query: catalogueQuery)
    }

    private func refreshCategoryGroups() {
        let grouped = Dictionary(grouping: store.items) { normalizedCategory($0.category) }
        categoryGroups = grouped.keys.sorted().map { key in
            CategoryGroup(
                id: key,
                category: key,
                items: grouped[key, default: []].sorted {
                    $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
            )
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    heroCard
                    LazyVStack(alignment: .leading, spacing: 14) {
                        catalogueActionsRow
                        searchField
                        if store.isLoading || (firebaseBackend.currentOrganization?.firestoreDocumentId ?? "").isEmpty {
                            ProgressView("Loading catalogue…")
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 40)
                        } else if isSearchingCatalogue {
                            if filteredItems.isEmpty {
                                Text("No items match")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 32)
                            } else {
                                Text("\(filteredItems.count) matches")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)
                                LazyVStack(spacing: 8) {
                                    ForEach(filteredItems) { item in
                                        Button { selectedItem = item } label: {
                                            catalogueRow(item)
                                        }
                                        .accessibilityIdentifier("materialCatalogueRoot.row.\(item.id)")
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                        } else if store.items.isEmpty {
                            emptyCatalogue
                        } else {
                            ForEach(categoryGroups) { group in
                                DisclosureGroup(
                                    isExpanded: Binding(
                                        get: { expandedCategories.contains(group.category) },
                                        set: { isExpanded in
                                            if isExpanded {
                                                expandedCategories.insert(group.category)
                                            } else {
                                                expandedCategories.remove(group.category)
                                            }
                                        }
                                    )
                                ) {
                                    LazyVStack(spacing: 8) {
                                        ForEach(group.items) { item in
                                            Button { selectedItem = item } label: {
                                                catalogueRow(item)
                                            }
                                            .accessibilityIdentifier("materialCatalogueRoot.row.\(item.id)")
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .padding(.top, 8)
                                } label: {
                                    HStack(spacing: 13) {
                                        PPIconTile(symbol: "square.stack.3d.up.fill", family: .trade, size: PPMetrics.menuIcon)
                                        Text(group.category.uppercased())
                                            .font(.footnote.weight(.semibold))
                                            .tracking(0.8)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        Text("\(group.items.count) item\(group.items.count == 1 ? "" : "s")")
                                            .font(.subheadline)
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                .tint(.secondary)
                                .padding(.vertical, 6)
                                .padding(.horizontal, 4)
                            }
                        }
                    }
                    .padding(.top, 18)
                    .padding(.bottom, 24)
                    .ppContentSheet()
                }
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Material catalogue")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("materialCatalogueRoot.done")
                }
            }
            .task(id: firebaseBackend.currentOrganization?.firestoreDocumentId ?? "") {
                let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId ?? ""
                guard !orgId.isEmpty else { return }
                store.setFirebaseBackend(firebaseBackend)
                await store.load()
                refreshCategoryGroups()
            }
            .listensWhileOpen("materialCatalogue", key: "materialCatalogue", firebaseBackend: firebaseBackend,
                              query: { $0.collection("materialCatalogue") }) {
                guard !(firebaseBackend.currentOrganization?.firestoreDocumentId ?? "").isEmpty else { return }
                await store.load()
                refreshCategoryGroups()
            }
            .onChange(of: store.searchGeneration) { _, _ in
                refreshCategoryGroups()
            }
            .sheet(isPresented: $showingAdd) {
                MaterialCatalogueEditorSheet(mode: .create) { item in
                    do {
                        try await store.save(item, opened: nil, mode: .create)
                        Feedback.saved(true)
                        return nil
                    } catch {
                        // The open form shows it; closed meanwhile, this page does.
                        if !showingAdd { saveError = error.localizedDescription }
                        Feedback.saved(false)
                        return error.localizedDescription
                    }
                }
                .environmentObject(userStore)
                .environmentObject(firebaseBackend)
            }
            .sheet(item: $selectedItem) { item in
                MaterialCatalogueDetailView(
                    item: item,
                    onEdit: {
                        selectedItem = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            editItem = item
                        }
                    },
                    onDelete: {
                        do {
                            try await store.delete(item.id)
                            selectedItem = nil
                            Feedback.saved(true)
                            return nil
                        } catch {
                            // The open page of the item shows it; closed meanwhile, this page does.
                            if selectedItem?.id != item.id { deleteError = error.localizedDescription }
                            Feedback.saved(false)
                            return error.localizedDescription
                        }
                    }
                )
                .environmentObject(store)
            }
            .sheet(item: $editItem) { item in
                MaterialCatalogueEditorSheet(mode: .edit(item)) { updated in
                    do {
                        try await store.save(updated, opened: item, mode: .update)
                        if selectedItem?.id == updated.id { selectedItem = updated }
                        Feedback.saved(true)
                        return nil
                    } catch {
                        if editItem?.id != item.id { saveError = error.localizedDescription }
                        Feedback.saved(false)
                        return error.localizedDescription
                    }
                }
                .environmentObject(userStore)
                .environmentObject(firebaseBackend)
            }
            .sheet(isPresented: $showingBulkImport) {
                MaterialCatalogueBulkImportView()
                    .environmentObject(userStore)
                    .environmentObject(firebaseBackend)
                    .environmentObject(store)
            }
            .alert("Could not save material", isPresented: Binding(
                get: { saveError != nil },
                set: { if !$0 { saveError = nil } }
            )) {
                Button("OK", role: .cancel) {}
                    .accessibilityIdentifier("materialCatalogueRoot.ok")
            } message: {
                Text(saveError ?? "")
            }
            .alert("Could not delete material", isPresented: Binding(
                get: { deleteError != nil },
                set: { if !$0 { deleteError = nil } }
            )) {
                Button("OK", role: .cancel) {}
                    .accessibilityIdentifier("materialCatalogueRoot.ok2")
            } message: {
                Text(deleteError ?? "")
            }
        }
    }

    /// Home-style navy header. Same values the old hero card showed.
    private var heroCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                PPOverviewTitle(eyebrow: "Catalogue", count: "\(store.items.count)", countLabel: "items")
                Spacer()
                PPIconTile(symbol: "shippingbox.fill", family: .trade, size: PPMetrics.quickCreateIcon)
            }
            HStack(alignment: .top, spacing: 12) {
                statTile(value: "\(store.brandCount)", label: "Brands")
                PPStatDivider()
                statTile(value: "\(max(store.categoryCount, categories.count))", label: "Categories")
                PPStatDivider()
                statTile(value: "\(store.countAddedToday())", label: "Added today")
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 12)
        .padding(.bottom, PPMetrics.headerBottomPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .ppNavyHeader()
    }

    private var catalogueActionsRow: some View {
        HStack(spacing: 10) {
            Button { showingBulkImport = true } label: {
                Label("Upload / Download", systemImage: "square.and.arrow.down")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            }
            .accessibilityIdentifier("materialCatalogueRoot.uploadOrDownloadCatalogue")
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .tint(MaterialsOrderingTheme.primary)
            .accessibilityLabel("Upload or download catalogue")

            Button { showingAdd = true } label: {
                Label("Add item", systemImage: "plus.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
            }
            .accessibilityIdentifier("materialCatalogueRoot.addCatalogueItem")
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint(MaterialsOrderingTheme.primary)
            .accessibilityLabel("Add catalogue item")
        }
    }

    private func statTile(value: String, label: String) -> some View {
        PPStat(value: value, label: label)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(MaterialsOrderingTheme.muted)
            TextField("Search by name, brand or code", text: $searchText)
                .accessibilityIdentifier("materialCatalogueRoot.searchByNameBrandOrCode")
                .font(.body)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func catalogueRow(_ item: MaterialCatalogItem) -> some View {
        HStack(alignment: .top, spacing: 10) {
            PPIconTile(symbol: "shippingbox.fill", family: .trade, size: PPMetrics.menuIcon)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(CanonicalBusinessEngine.materialBrandText(item.brand)) // RULEBOOK 1.58.0: "N/A" when none
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    if let code = item.productCode, !code.isEmpty {
                        Text(code)
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(MaterialsOrderingTheme.primary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(MaterialsOrderingTheme.primaryTint)
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                    // RULEBOOK 1.48.0: "Drum · 50m in one" (`MATERIAL_ORDER_UNIT_DETAILS` label + `materialContentText`).
                    Text(item.orderUnitSummary)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(MaterialsOrderingTheme.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(PPColor.well)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                    // RULEBOOK 1.48.0: Size through `materialSizeText` (the "1.0" placeholder hidden); no "Length:".
                    if !item.sizeDisplay.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("Size: \(item.sizeDisplay)")
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(MaterialsOrderingTheme.muted)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(PPColor.well)
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                    }
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(14)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
    }

    private var emptyCatalogue: some View {
        VStack(spacing: 12) {
            PPIconTile(symbol: "shippingbox.fill", family: .trade, size: PPMetrics.quickActionIcon, lifted: true)
            Text(store.errorMessage == nil ? "No catalogue items yet" : "Catalogue could not be loaded")
                .font(.system(.title3, design: .rounded))
                .fontWeight(.bold)
                .multilineTextAlignment(.center)
            Text(store.errorMessage ?? "Add materials manually or update the catalogue from a CSV.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .padding(.horizontal, 20)
        .background(PPColor.card, in: RoundedRectangle(cornerRadius: PPMetrics.cardRadius, style: .continuous))
    }

    private func normalizedCategory(_ value: String?) -> String {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? "Other" : trimmed
    }
}

// MARK: - Editor

private enum MaterialCatalogueEditorMode {
    case create
    case edit(MaterialCatalogItem)
}

private struct MaterialCatalogueEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend

    let mode: MaterialCatalogueEditorMode
    /// Nil when it was saved, else why not: the form then stays open with what was typed.
    let onSave: (MaterialCatalogItem) async -> String?

    /// One item per open form: pressing Save again after a refused save never makes a second one.
    @State private var newItemId = UUID()
    @State private var isSaving = false
    @State private var saveRefusal: String?

    @State private var name = ""
    @State private var brand = ""
    @State private var productCode = ""
    /// RULEBOOK 1.48.0: the default order unit and what is in one (the quantity is not used for a catalogue item).
    @State private var quantityDraft = MaterialQuantityDraft.newLine
    /// The item as opened: what is in one is checked only when the unit or it changed.
    @State private var originalQuantity: MaterialQuantityDraft?
    @State private var contentError: String?
    @State private var sizeValue = ""
    @State private var category = ""
    @State private var showingDuplicateAlert = false
    @State private var duplicateMatch: MaterialCatalogItem?
    @State private var pendingSaveItem: MaterialCatalogItem?

    @StateObject private var store = MaterialCatalogStore()

    private var categorySuggestions: [String] {
        let typed = category.trimmingCharacters(in: .whitespacesAndNewlines)
        let categories = Array(
            Set(
                store.items
                    .compactMap { $0.category?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            )
        )
        .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        guard !typed.isEmpty else { return Array(categories.prefix(6)) }
        return categories.filter {
            $0.localizedCaseInsensitiveContains(typed) && $0.caseInsensitiveCompare(typed) != .orderedSame
        }
        .prefix(6)
        .map { $0 }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    fieldSection(title: "Item details") {
                        textFieldRow(label: "Name", text: $name, required: true)
                        textFieldRow(label: "Category", text: $category, required: true, placeholder: "e.g. Electrical")
                        textFieldRow(label: "Manufacturer / Brand", text: $brand, required: false)
                        textFieldRow(label: "Product code", text: $productCode, required: false)
                    }
                    if !categorySuggestions.isEmpty {
                        suggestionRow(title: "Category suggestions", options: categorySuggestions) { selected in
                            category = selected
                        }
                    }
                    Text("ORDER UNIT")
                        .font(.footnote.weight(.semibold))
                        .tracking(0.8)
                        .foregroundStyle(.secondary)
                    // RULEBOOK 1.48.0 `MATERIAL_ORDER_UNITS` / `MATERIAL_ORDER_UNIT_DETAILS` (label and hint).
                    LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                        ForEach(CanonicalBusinessEngine.materialOrderUnits, id: \.self) { u in
                            let detail = CanonicalBusinessEngine.materialOrderUnitDetails[u]
                            Button {
                                quantityDraft.orderUnit = u
                                quantityDraft.fitMeasureToUnit()
                            } label: {
                                Text(detail?.label ?? u)
                                    .font(.system(size: 11, weight: .medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(quantityDraft.orderUnit == u ? MaterialsOrderingTheme.primaryTint : MaterialsOrderingTheme.cardBackground)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 11)
                                            .stroke(quantityDraft.orderUnit == u ? MaterialsOrderingTheme.primary : MaterialsOrderingTheme.border, lineWidth: quantityDraft.orderUnit == u ? 1.5 : 0.5)
                                    )
                                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                            }
                            .accessibilityIdentifier("materialCatalogueEditor.row.\(u)")
                            .buttonStyle(.plain)
                        }
                    }
                    if let hint = CanonicalBusinessEngine.materialOrderUnitDetails[quantityDraft.orderUnit]?.hint {
                        Text(hint)
                            .font(.system(size: 11))
                            .foregroundStyle(MaterialsOrderingTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !quantityDraft.measures.isEmpty {
                        HStack(spacing: 8) {
                            textFieldRow(label: "What's in one", text: $quantityDraft.contentAmountText, required: false, placeholder: "Optional, e.g. 50")
                            Picker("Measure", selection: Binding(
                                get: { quantityDraft.contentMeasure ?? quantityDraft.measures.first ?? "" },
                                set: { quantityDraft.contentMeasure = $0 }
                            )) {
                                ForEach(quantityDraft.measures, id: \.self) { measure in
                                    Text(measure).tag(measure)
                                }
                            }
                            .accessibilityIdentifier("materialCatalogueEditor.contentMeasure")
                            .pickerStyle(.menu)
                        }
                    }
                    if let contentError {
                        Text(contentError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                    textFieldRow(label: "Size", text: $sizeValue, required: false, placeholder: "Optional")
                }
                .padding(16)
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle(modeTitle)
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("materialCatalogueEditor.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { attemptSave() } label: {
                        if isSaving {
                            ProgressView().tint(.white)
                        } else {
                            Text("Save")
                        }
                    }
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("materialCatalogueEditor.save")
                        .disabled(isSaving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                store.setFirebaseBackend(firebaseBackend)
                Task { await store.load() }
                if case .edit(let item) = mode {
                    name = item.name
                    brand = CanonicalBusinessEngine.materialBrandStored(item.brand)
                    productCode = item.productCode ?? ""
                    let opened = MaterialQuantityDraft(quantity: 1, model: item.effectiveQuantityModel)
                    quantityDraft = opened
                    originalQuantity = opened
                    sizeValue = item.size ?? ""
                    category = item.category ?? "Other"
                }
            }
            .alert("Duplicate material", isPresented: $showingDuplicateAlert) {
                Button("Cancel", role: .cancel) {
                    pendingSaveItem = nil
                    duplicateMatch = nil
                }
                    .accessibilityIdentifier("materialCatalogueEditor.cancel2")
                Button("Add anyway") {
                    if let item = pendingSaveItem { save(item) }
                }
                    .accessibilityIdentifier("materialCatalogueEditor.addAnyway")
            } message: {
                if let duplicateMatch {
                    Text("“\(duplicateMatch.name)” with code “\(duplicateMatch.productCode ?? "—")” is already in your catalogue. Add this entry anyway?")
                }
            }
            .alert("Could not save material", isPresented: Binding(
                get: { saveRefusal != nil },
                set: { if !$0 { saveRefusal = nil } }
            )) {
                Button("OK", role: .cancel) { saveRefusal = nil }
                    .accessibilityIdentifier("materialCatalogueEditor.notSavedOk")
            } message: {
                Text(saveRefusal ?? "")
            }
        }
    }

    private var modeTitle: String {
        if case .edit = mode { return "Edit material" }
        return "New material"
    }

    /// The form closes once the item is saved. A refused save keeps it open with the reason.
    private func save(_ item: MaterialCatalogItem) {
        guard !isSaving else { return }
        isSaving = true
        Task {
            saveRefusal = await onSave(item)
            isSaving = false
            if saveRefusal == nil { dismiss() }
        }
    }

    private func attemptSave() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBrand = brand.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = productCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let size = sizeValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let cat = category.trimmingCharacters(in: .whitespacesAndNewlines)
        // RULEBOOK 1.48.0 `materialContentError`, only when the unit or what is in one changed.
        if originalQuantity.map({ quantityDraft.model != $0.model }) ?? true,
           let error = CanonicalBusinessEngine.materialContentError(
            amount: quantityDraft.contentAmountText.trimmingCharacters(in: .whitespacesAndNewlines),
            measure: quantityDraft.contentMeasure ?? quantityDraft.measures.first,
            orderUnit: quantityDraft.orderUnit
           ) {
            contentError = error
            return
        }
        contentError = nil

        let uid = firebaseBackend.currentUser?.uid ?? Auth.auth().currentUser?.uid ?? ""
        let creator = userStore.currentUser?.fullName ?? userStore.currentUser?.email ?? "Admin"

        let existingId: UUID
        if case .edit(let item) = mode {
            existingId = item.id
        } else {
            existingId = newItemId
        }

        let model = quantityDraft.model
        let editedItem: MaterialCatalogItem? = {
            if case .edit(let existing) = mode { return existing }
            return nil
        }()
        let item = MaterialCatalogItem(
            id: existingId,
            name: trimmedName,
            brand: CanonicalBusinessEngine.materialBrandStored(trimmedBrand), // RULEBOOK 1.58.0: blank saves ''
            productCode: code.isEmpty ? nil : code,
            // The old fields are written by `materialCatalogueItemFields` from the order unit; kept as stored here.
            defaultUnit: editedItem?.defaultUnit ?? .number,
            orderUnit: model.orderUnit,
            contentAmount: model.contentAmount,
            contentMeasure: model.contentMeasure,
            size: size.isEmpty ? nil : size,
            length: editedItem?.length,
            lengthUnit: editedItem?.lengthUnit,
            category: cat.isEmpty ? "Other" : cat,
            createdAt: {
                if case .edit(let existing) = mode { return existing.createdAt }
                return Date()
            }(),
            createdByUserId: {
                if case .edit(let existing) = mode { return existing.createdByUserId }
                return uid
            }(),
            createdByName: {
                if case .edit(let existing) = mode { return existing.createdByName }
                return creator
            }()
        )

        if case .edit = mode {
            save(item)
            return
        }

        if let match = MaterialCatalogDuplicateDetection.findCatalogueMatch(
            name: trimmedName,
            productCode: code.isEmpty ? nil : code,
            in: store.items
        ) {
            duplicateMatch = match
            pendingSaveItem = item
            showingDuplicateAlert = true
        } else {
            save(item)
        }
    }

    @ViewBuilder
    private func fieldSection(title: String, @ViewBuilder content: () -> some View) -> some View {
        Text(title.uppercased())
            .font(.footnote.weight(.semibold))
            .tracking(0.8)
            .foregroundStyle(.secondary)
        content()
            .background(PPColor.card)
            .clipShape(RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
    }

    private func textFieldRow(label: String, text: Binding<String>, required: Bool, placeholder: String = "") -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 2) {
                Text(label)
                    .font(.system(size: 10))
                    .foregroundStyle(MaterialsOrderingTheme.muted)
                if required {
                    Text("*").foregroundStyle(MaterialsOrderingTheme.danger)
                }
            }
            TextField(placeholder.isEmpty ? label : placeholder, text: text)
                .accessibilityIdentifier("materialCatalogueEditor.textFieldRow")
                .font(.system(size: 13, weight: .medium))
        }
        .padding(.vertical, 11)
        .padding(.horizontal, 14)
        .overlay(alignment: .bottom) {
            Rectangle().fill(MaterialsOrderingTheme.border).frame(height: 0.5)
        }
    }

    private func suggestionRow(title: String, options: [String], onSelect: @escaping (String) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title.uppercased())
                .font(.footnote.weight(.semibold))
                .tracking(0.8)
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(options, id: \.self) { option in
                        Button {
                            onSelect(option)
                        } label: {
                            Text(option)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(MaterialsOrderingTheme.primary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(MaterialsOrderingTheme.primaryTint)
                                .clipShape(Capsule())
                        }
                        .accessibilityIdentifier("materialCatalogueEditor.row.\(option).\(AccessibilityID.token(option))")
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}

// MARK: - Detail

private struct MaterialCatalogueDetailView: View {
    @Environment(\.dismiss) private var dismiss
    let item: MaterialCatalogItem
    let onEdit: () -> Void
    /// Nil when it was removed, else why not.
    let onDelete: () async -> String?

    @State private var showingDeleteConfirm = false
    @State private var isDeleting = false
    @State private var deleteRefusal: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.name)
                            .font(.system(.title3, design: .rounded))
                            .fontWeight(.bold)
                        Text(CanonicalBusinessEngine.materialBrandText(item.brand))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        if let code = item.productCode {
                            Text("Code: \(code)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(MaterialsOrderingTheme.primary)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(PPColor.card)
                    .clipShape(RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))

                    // RULEBOOK 1.48.0: "Drum · 50m in one"; Size through `materialSizeText`; no separate Length.
                    specRow(label: "Order unit", value: item.orderUnitSummary)
                    specRow(label: "Size", value: item.sizeDisplay.isEmpty ? "—" : item.sizeDisplay)
                    specRow(label: "Category", value: item.category ?? "—")
                    specRow(label: "Added", value: "\(item.createdAt.organizationText(date: .abbreviated, time: .omitted)) by \(item.createdByName)")

                    Button(role: .destructive) { showingDeleteConfirm = true } label: {
                        Label("Remove from catalogue", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("materialCatalogueDetail.removeFromCatalogue")
                    .padding()
                    .background(PPColor.card)
                    .clipShape(RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
                }
                .padding(16)
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Item details")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("materialCatalogueDetail.close")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Edit") {
                        dismiss()
                        onEdit()
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(.white)
                    .accessibilityIdentifier("materialCatalogueDetail.edit")
                }
            }
            .confirmationDialog("Remove from catalogue?", isPresented: $showingDeleteConfirm) {
                Button("Remove", role: .destructive) {
                    guard !isDeleting else { return }
                    isDeleting = true
                    Task {
                        deleteRefusal = await onDelete()
                        isDeleting = false
                    }
                }
                    .accessibilityIdentifier("materialCatalogueDetail.remove")
                Button("Cancel", role: .cancel) {}
                    .accessibilityIdentifier("materialCatalogueDetail.cancel")
            }
            .alert("Could not delete material", isPresented: Binding(
                get: { deleteRefusal != nil },
                set: { if !$0 { deleteRefusal = nil } }
            )) {
                Button("OK", role: .cancel) { deleteRefusal = nil }
                    .accessibilityIdentifier("materialCatalogueDetail.notDeletedOk")
            } message: {
                Text(deleteRefusal ?? "")
            }
        }
    }

    private func specRow(label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.footnote)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(.body.weight(.medium))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Bulk import

struct MaterialCatalogueBulkImportView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var store: MaterialCatalogStore

    @State private var showingFilePicker = false
    @State private var pendingImportMode: MaterialCatalogueCSVImportMode = .updateExisting
    @State private var showReplaceConfirm = false
    @State private var importError: String?
    /// RULEBOOK 1.48.0: rows the rulebook refused ("Row N: …"), shown before the other rows are imported.
    @State private var pendingRowErrors: [String] = []
    @State private var pendingRows: [MaterialCatalogCSVRow] = []
    @State private var isImporting = false
    @State private var importResult: MaterialCatalogueCSVImportResult?
    @State private var shareURL: URL?
    @State private var showShareSheet = false
    @State private var showCSVDownloadWarning = false
    @State private var pendingDownload: CatalogueDownloadKind = .currentCatalogue

    private enum CatalogueDownloadKind {
        case currentCatalogue
        case blankTemplate
    }

    private var isBusy: Bool { isImporting || store.importProgress != nil }

    private var displayedProgress: MaterialCatalogueImportProgress? {
        if importResult != nil { return nil }
        if let progress = store.importProgress { return progress }
        if isImporting {
            return MaterialCatalogueImportProgress(completed: 0, total: 1, phase: "Preparing catalogue…")
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    infoBanner

                    Text("STEP 1 · DOWNLOAD")
                        .font(.footnote.weight(.semibold))
                        .tracking(0.8)
                        .foregroundStyle(.secondary)

                    Button {
                        pendingDownload = .currentCatalogue
                        showCSVDownloadWarning = true
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.system(size: 18))
                                Text("Download Material Catalogue")
                                    .font(.system(size: 14, weight: .semibold))
                            }
                            Text("(download your current material catalogue to update, remove and add new materials)")
                                .font(.system(size: 11))
                                .foregroundStyle(.white.opacity(0.9))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .background(MaterialsOrderingTheme.primaryGradient)
                        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
                    }
                    .accessibilityIdentifier("materialCatalogueBulkImport.arrowDownCircleFill")
                    .buttonStyle(.plain)
                    .disabled(isBusy)

                    Button {
                        pendingDownload = .blankTemplate
                        showCSVDownloadWarning = true
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "doc.badge.plus")
                                .font(.system(size: 16))
                                .foregroundStyle(MaterialsOrderingTheme.primary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Download blank template")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(MaterialsOrderingTheme.ink)
                                Text("Headers only — use this to start a brand new list")
                                    .font(.system(size: 11))
                                    .foregroundStyle(MaterialsOrderingTheme.muted)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(14)
                        .background(PPColor.card)
                        .clipShape(RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous))
                    }
                    .accessibilityIdentifier("materialCatalogueBulkImport.docBadgePlus")
                    .buttonStyle(.plain)
                    .disabled(isBusy)

                    Text("STEP 2 · UPLOAD UPDATED CATALOGUE")
                        .font(.footnote.weight(.semibold))
                        .tracking(0.8)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)

                    csvDropZone(
                        title: "Use this to upload your updated catalogue",
                        subtitle: "Upload your full edited catalogue. New rows are added, matching rows are updated, and rows missing from the sheet are removed.",
                        icon: "arrow.up.doc.fill",
                        accent: MaterialsOrderingTheme.primary,
                        dashedColor: MaterialsOrderingTheme.primary.opacity(0.45)
                    ) {
                        pendingImportMode = .updateExisting
                        showingFilePicker = true
                    }

                    Text("STEP 3 · REPLACE ENTIRE CATALOGUE")
                        .font(.footnote.weight(.semibold))
                        .tracking(0.8)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)

                    csvDropZone(
                        title: "Use this to upload a brand new catalogue",
                        subtitle: "Erases every current catalogue item, then imports this file as new materials.",
                        icon: "arrow.triangle.2.circlepath",
                        accent: MaterialsOrderingTheme.warn,
                        dashedColor: MaterialsOrderingTheme.warn.opacity(0.55)
                    ) {
                        showReplaceConfirm = true
                    }

                    Text("Edit on a laptop if you can, then save as .csv and upload here. Leave Catalogue ID blank for brand new rows.")
                        .font(.system(size: 11))
                        .foregroundStyle(MaterialsOrderingTheme.muted)
                }
                .padding(16)
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Catalogue CSV")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .fontWeight(.semibold)
                        .accessibilityIdentifier("materialCatalogueBulkImport.close")
                        .disabled(isBusy)
                }
            }
            .interactiveDismissDisabled(isBusy)
            .fileImporter(
                isPresented: $showingFilePicker,
                // RULEBOOK 1.48.0: CSV files only (`materialCatalogueCsvFileError` refuses anything else too).
                allowedContentTypes: [.commaSeparatedText],
                allowsMultipleSelection: false
            ) { result in
                handleFileImport(result)
            }
            .sheet(isPresented: $showShareSheet) {
                if let shareURL {
                    MaterialTemplateShareSheet(activityItems: [shareURL])
                }
            }
            .alert("Import error", isPresented: Binding(
                get: { importError != nil },
                set: { if !$0 { importError = nil } }
            )) {
                Button("OK", role: .cancel) {}
                    .accessibilityIdentifier("materialCatalogueBulkImport.ok")
            } message: {
                Text(importError ?? "")
            }
            .alert("Some rows cannot be imported", isPresented: Binding(
                get: { !pendingRowErrors.isEmpty },
                set: { if !$0 { pendingRowErrors = [] } }
            )) {
                Button("Cancel", role: .cancel) { pendingRows = [] }
                    .accessibilityIdentifier("materialCatalogueBulkImport.rowErrorsCancel")
                if !pendingRows.isEmpty {
                    Button("Import the other rows") {
                        let rows = pendingRows
                        pendingRows = []
                        Task { await importRows(rows, mode: pendingImportMode) }
                    }
                    .accessibilityIdentifier("materialCatalogueBulkImport.importOtherRows")
                }
            } message: {
                let shown = pendingRowErrors.prefix(8).joined(separator: "\n")
                let more = pendingRowErrors.count > 8 ? "\n…and \(pendingRowErrors.count - 8) more" : ""
                Text(shown + more)
            }
            .alert("⚠️ CSV Warning", isPresented: $showCSVDownloadWarning) {
                Button("Cancel", role: .cancel) {}
                    .accessibilityIdentifier("materialCatalogueBulkImport.cancel")
                Button("Download CSV") { prepareDownload() }
                    .accessibilityIdentifier("materialCatalogueBulkImport.downloadCSV")
            } message: {
                Text("When re-importing the file for a batch upload, make sure you save the file as csv and not .xls (excel) or .numbers (for mac). The batch upload function can only read .csv files. The template you download will be .csv by default.")
            }
            .overlay {
                if showReplaceConfirm {
                    replaceConfirmOverlay
                } else if let result = importResult {
                    importSummaryOverlay(result)
                } else if let progress = displayedProgress {
                    importProgressOverlay(progress)
                }
            }
        }
    }

    private var infoBanner: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(MaterialsOrderingTheme.primary)
            VStack(alignment: .leading, spacing: 4) {
                Text("Download the full catalogue, edit it, then upload that same file. Catalogue ID keeps each row linked so jobs stay attached. Rows you delete from the sheet are removed from the app. New rows can leave Catalogue ID blank.")
                    .font(.system(size: 11, weight: .medium))
                Text("Matching uses Catalogue ID first, then name + product code. Duplicate rows in the file are skipped automatically.")
                    .font(.system(size: 11))
                    .foregroundStyle(MaterialsOrderingTheme.primary.opacity(0.85))
            }
            .foregroundStyle(MaterialsOrderingTheme.primary)
        }
        .padding(12)
        .background(MaterialsOrderingTheme.primaryTint)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func csvDropZone(
        title: String,
        subtitle: String,
        icon: String,
        accent: Color,
        dashedColor: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 26))
                    .foregroundStyle(accent)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MaterialsOrderingTheme.ink)
                    .multilineTextAlignment(.center)
                Text("Drop CSV or tap to browse")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(accent)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(MaterialsOrderingTheme.muted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text(CanonicalBusinessEngine.materialCatalogueCsvLimitText)
                    .font(.system(size: 10))
                    .foregroundStyle(MaterialsOrderingTheme.muted)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.vertical, 22)
            .background(MaterialsOrderingTheme.cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(style: StrokeStyle(lineWidth: 1.8, dash: [7]))
                    .foregroundStyle(dashedColor)
            )
        }
        .accessibilityIdentifier("materialCatalogueBulkImport.dropCSVOrTapToBrowse")
        .buttonStyle(.plain)
        .disabled(isBusy)
    }

    private var replaceConfirmOverlay: some View {
        ZStack {
            Color.black.opacity(0.38)
                .ignoresSafeArea()
                
                .accessibilityIdentifier("materialCatalogueBulkImport.tap").onTapGesture { showReplaceConfirm = false }
            MaterialCatalogueReplaceConfirm(
                onContinue: {
                    showReplaceConfirm = false
                    pendingImportMode = .replaceAll
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        showingFilePicker = true
                    }
                },
                onCancel: { showReplaceConfirm = false }
            )
            .padding(22)
        }
    }

    private func importProgressOverlay(_ progress: MaterialCatalogueImportProgress) -> some View {
        ZStack {
            Color.black.opacity(0.38).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "shippingbox.fill")
                        .foregroundStyle(MaterialsOrderingTheme.primary)
                    Text(progress.phase)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(MaterialsOrderingTheme.ink)
                }
                ProgressView(value: progress.fraction)
                    .tint(MaterialsOrderingTheme.primary)
                HStack {
                    Text("\(progress.completed) of \(progress.total)")
                    Spacer()
                    Text("\(Int((progress.fraction * 100).rounded()))%")
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(MaterialsOrderingTheme.muted)
                Text("Keep this screen open until the upload finishes.")
                    .font(.system(size: 11))
                    .foregroundStyle(MaterialsOrderingTheme.muted)
            }
            .padding(20)
            .frame(maxWidth: 360)
            .background(MaterialsOrderingTheme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(MaterialsOrderingTheme.border, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.12), radius: 18, y: 8)
            .padding(22)
        }
    }

    private func importSummaryOverlay(_ result: MaterialCatalogueCSVImportResult) -> some View {
        ZStack {
            Color.black.opacity(0.38)
                .ignoresSafeArea()
                
                .accessibilityIdentifier("materialCatalogueBulkImport.tap2").onTapGesture { dismiss() }
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.title3)
                        .foregroundStyle(MaterialsOrderingTheme.success)
                    Text(result.totalTouched == 0 ? "No changes needed" : "Catalogue updated")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(MaterialsOrderingTheme.ink)
                }
                VStack(spacing: 8) {
                    summaryRow(label: "Added", value: result.added, tint: MaterialsOrderingTheme.success)
                    summaryRow(label: "Updated", value: result.updated, tint: MaterialsOrderingTheme.primary)
                    summaryRow(label: "Removed", value: result.removed, tint: MaterialsOrderingTheme.danger)
                    summaryRow(label: "Duplicates skipped", value: result.skippedDuplicates, tint: MaterialsOrderingTheme.warn)
                }
                Button {
                    dismiss()
                } label: {
                    Text("Done")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(MaterialsOrderingTheme.primary)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .accessibilityIdentifier("materialCatalogueBulkImport.done")
                .buttonStyle(.plain)
            }
            .padding(20)
            .frame(maxWidth: 360)
            .background(MaterialsOrderingTheme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(MaterialsOrderingTheme.border, lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.12), radius: 18, y: 8)
            .padding(22)
        }
    }

    private func summaryRow(label: String, value: Int, tint: Color) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 13))
                .foregroundStyle(MaterialsOrderingTheme.muted)
            Spacer()
            Text("\(value)")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(MaterialsOrderingTheme.pageBackground)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func prepareDownload() {
        do {
            switch pendingDownload {
            case .currentCatalogue:
                shareURL = try MaterialCatalogCSV.writeCatalogueToTemporaryFile(items: store.items)
            case .blankTemplate:
                shareURL = try MaterialCatalogCSV.writeTemplateToTemporaryFile()
            }
            showShareSheet = shareURL != nil
        } catch {
            importError = error.localizedDescription
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            importError = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            guard url.startAccessingSecurityScopedResource() else {
                importError = "Could not access the selected file."
                return
            }
            defer { url.stopAccessingSecurityScopedResource() }
            do {
                // RULEBOOK 1.48.0: read on the device only (never uploaded); the rulebook decides what is accepted.
                let data = try Data(contentsOf: url)
                let parsed = try MaterialCatalogCSV.parse(data: data, fileName: url.lastPathComponent)
                if !parsed.errors.isEmpty {
                    pendingRows = parsed.rows
                    pendingRowErrors = parsed.errors
                    return
                }
                Task { await importRows(parsed.rows, mode: pendingImportMode) }
            } catch {
                importError = error.localizedDescription
            }
        }
    }

    private func importRows(_ rows: [MaterialCatalogCSVRow], mode: MaterialCatalogueCSVImportMode) async {
        isImporting = true
        defer { isImporting = false }
        let uid = firebaseBackend.currentUser?.uid ?? Auth.auth().currentUser?.uid ?? ""
        let name = userStore.currentUser?.fullName ?? "Admin"
        do {
            importResult = try await store.importCSV(
                rows,
                mode: mode,
                createdByUserId: uid,
                createdByName: name
            )
            Feedback.saved(true)
        } catch {
            importError = error.localizedDescription
            Feedback.saved(false)
        }
    }
}

private struct MaterialCatalogueReplaceConfirm: View {
    let onContinue: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(MaterialsOrderingTheme.warn)
                Text("Replace entire catalogue?")
                    .font(.headline)
                    .foregroundStyle(MaterialsOrderingTheme.ink)
            }
            Text("Are you sure you want to upload a new catalogue? If you do this, then all current catalogue items will be erased. Please download your current template and save this before using this option.")
                .font(.subheadline)
                .foregroundStyle(MaterialsOrderingTheme.ink)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button(action: onContinue) {
                    Text("Continue")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(MaterialsOrderingTheme.success)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .accessibilityIdentifier("materialCatalogueReplaceConfirm.continue")
                .buttonStyle(.plain)
                Button(action: onCancel) {
                    Text("Cancel")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(MaterialsOrderingTheme.danger)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .accessibilityIdentifier("materialCatalogueReplaceConfirm.cancel")
                .buttonStyle(.plain)
            }
        }
        .padding(18)
        .background(MaterialsOrderingTheme.cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(MaterialsOrderingTheme.border, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.12), radius: 18, y: 8)
    }
}

private struct MaterialTemplateShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
