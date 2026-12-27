//
//  MaterialsView.swift
//  Project Planner
//
//  Created by Assistant on 2025.
//

import SwiftUI
import FirebaseAuth
import FirebaseFirestore

struct MaterialsView: View {
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var smartCache: SmartCacheService
    
    let project: Project
    
    @State private var selectedDate: Date = Date()
    @State private var currentWeek: Date = Date()
    @State private var materials: [MaterialItem] = []
    @State private var isLoading = false
    /// The last read failed, or found nothing without the server: an empty day then says so, never "No materials".
    @State private var listNotRead = false
    @State private var materialsListener: ListenerRegistration?
    @State private var showMaterialsRetentionNotice = false
    
    var body: some View {
        Group {
            if isLoading {
                ProgressView("Loading materials...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if userStore.isOperativeMode() {
                OperativeMaterialsPanel(
                    project: project,
                    listNotRead: listNotRead,
                    selectedDate: $selectedDate,
                    currentWeek: $currentWeek,
                    materials: $materials
                )
                .environmentObject(userStore)
                .environmentObject(firebaseBackend)
            } else {
                AdminManagerMaterialsView(
                    project: project,
                    listNotRead: listNotRead,
                    selectedDate: $selectedDate,
                    currentWeek: $currentWeek,
                    materials: $materials
                )
                .environmentObject(userStore)
                .environmentObject(firebaseBackend)
            }
        }
        .background(PPColor.page.ignoresSafeArea())
        .ppNavyNavigationBar()
        .task(id: firebaseBackend.currentOrganization?.firestoreDocumentId ?? "") {
            guard !(firebaseBackend.currentOrganization?.firestoreDocumentId ?? "").isEmpty else { return }
            await MainActor.run {
                let today = OrganizationRulebookContext.calendar.startOfDay(for: Date())
                selectedDate = today
                currentWeek = today
            }
            await loadMaterials(isInitial: true)
            await attachMaterialsListener()
        }
        .refreshable {
            await loadMaterials(isInitial: false)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("reloadMaterials"))) { note in
            Task {
                if let intervals = note.userInfo?["materialBookingDayIntervals"] as? [TimeInterval], !intervals.isEmpty {
                    await MainActor.run {
                        let cal = OrganizationRulebookContext.calendar
                        let days = intervals.map { cal.startOfDay(for: Date(timeIntervalSince1970: $0)) }
                        if let target = days.min() {
                            selectedDate = target
                            currentWeek = target
                        }
                    }
                }
                await loadMaterials(isInitial: false)
            }
        }
        .onDisappear {
            materialsListener?.remove()
            materialsListener = nil
        }
        .alert("Materials orders retention", isPresented: $showMaterialsRetentionNotice) {
            Button("OK") {
                if let uid = firebaseBackend.currentUser?.uid, !uid.isEmpty {
                    UserDefaults.standard.set(true, forKey: Self.materialsRetentionNoticeKey(userId: uid, projectId: project.id))
                }
            }
                .accessibilityIdentifier("materials.ok")
        } message: {
            Text("Material orders are kept in the app for about one year per job (by the date the material is needed). Older lines are removed automatically to keep lists manageable.")
        }
    }
    
    private static func materialsRetentionNoticeKey(userId: String, projectId: UUID) -> String {
        "materialsOneYearRetentionNoticeShown_\(userId)_\(projectId.uuidString)"
    }
    
    /// When Firestore returns rows, the week strip may still be on “this week” while all bookings are on other dates — jump to a week that has data.
    private func syncWeekSelectionToLoadedMaterialsIfNothingForCurrentDay() {
        guard !materials.isEmpty else { return }
        let calendar = OrganizationRulebookContext.calendar
        let selectedDay = calendar.startOfDay(for: selectedDate)
        let hasMatch = materials.contains { calendar.isDate(calendar.startOfDay(for: $0.date), inSameDayAs: selectedDay) }
        if hasMatch { return }
        let uniqueDays = materials.map { calendar.startOfDay(for: $0.date) }.sorted()
        // Prefer the “needed” date nearest to what the user already has selected (avoids snapping to an unrelated
        // past week when they just booked a future day, then a stale listener snapshot runs sync).
        let targetDay = uniqueDays.min(by: { a, b in
            let da = abs(a.timeIntervalSince1970 - selectedDay.timeIntervalSince1970)
            let db = abs(b.timeIntervalSince1970 - selectedDay.timeIntervalSince1970)
            if da != db { return da < db }
            return a < b
        }) ?? uniqueDays[0]
        selectedDate = targetDay
        currentWeek = targetDay
    }
    
    private func queueMaterialsRetentionNoticeIfNeeded() {
        guard !userStore.isOperativeMode() else { return }
        guard let uid = firebaseBackend.currentUser?.uid, !uid.isEmpty else { return }
        let key = Self.materialsRetentionNoticeKey(userId: uid, projectId: project.id)
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        showMaterialsRetentionNotice = true
    }
    
    private func loadMaterials(isInitial: Bool) async {
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { 
            logAndReportError("❌ [MaterialsView] No organization ID for loading materials")
            return 
        }
        if isInitial {
            await MainActor.run { isLoading = true }
        }
        
        print("📦 [MaterialsView] Loading materials for project: \(project.id) (org: \(organizationId)) initial=\(isInitial)")
        do {
            let read = try await firebaseBackend.loadMaterialItemsReportingServer(organizationId: organizationId, projectId: project.id)
            let loadedMaterials = read.items
            let merged = MaterialOfflineService.mergedMaterials(
                organizationId: organizationId,
                projectId: project.id,
                remote: loadedMaterials
            )
            await MainActor.run {
                materials = merged
                listNotRead = ListNotRead.notRead(rows: merged.count, fromServer: read.fromServer)
                print("✅ [MaterialsView] Loaded \(loadedMaterials.count) materials and updated @State")
                if merged.isEmpty {
                    print("   ⚠️ WARNING: No materials found in Firebase for this project!")
                } else {
                    print("   Materials loaded:")
                    for material in loadedMaterials {
                        print("     - \(material.material) for date: \(material.date)")
                    }
                }
                if !isInitial {
                    syncWeekSelectionToLoadedMaterialsIfNothingForCurrentDay()
                }
                queueMaterialsRetentionNoticeIfNeeded()
                if isInitial {
                    isLoading = false
                }
            }
        } catch {
            logAndReportError("❌ [MaterialsView] Error loading materials: \(error.localizedDescription)")
            await MainActor.run {
                listNotRead = materials.isEmpty
                if isInitial {
                    isLoading = false
                }
            }
        }
    }

    private func attachMaterialsListener() async {
        guard let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else { return }
        guard let orgId = try? await firebaseBackend.resolveOrganizationIdForMaterials(preferredOrganizationId: organizationId) else {
            logAndReportError("❌ [MaterialsView] Could not resolve org for materials listener")
            return
        }
        await MainActor.run {
            materialsListener?.remove()
            materialsListener = firebaseBackend.observeMaterialItems(
                organizationId: orgId,
                projectId: project.id
            ) { updated, _ in
                // `observeMaterialItems` already ignores empty cache-only snapshots (see FirebaseBackend), so we
                // always apply non-empty and server snapshots here. Do not skip cache updates when `materials`
                // is non-empty: that blocked newly saved rows from ever appearing if a cached full snapshot
                // arrived after the initial load (common right after "Submit All" while other days already had lines).
                materials = MaterialOfflineService.mergedMaterials(
                    organizationId: orgId,
                    projectId: project.id,
                    remote: updated
                )
                listNotRead = false
            }
        }
    }
}

// MARK: - Operative Materials View

private struct OperativeMaterialsView: View {
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var smartCache: SmartCacheService
    
    let project: Project
    @Binding var selectedDate: Date
    @Binding var currentWeek: Date
    @Binding var materials: [MaterialItem]
    
    @State private var showingAddMaterial = false
    @State private var deleteErrorMessage = ""
    @State private var showingDeleteErrorAlert = false
    
    var body: some View {
        VStack(spacing: 0) {
            // Week Navigation
            weekNavigationView
            
            // Week Calendar
            weekCalendarView
            
            // Materials List for Selected Day
            materialsListView
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showingAddMaterial) {
            AddMaterialView(
                project: project,
                date: selectedDate,
                isPresented: $showingAddMaterial
            )
            .environmentObject(userStore)
            .environmentObject(firebaseBackend)
        }
    }
    
    private var weekNavigationView: some View {
        HStack {
            Button(action: { changeWeek(by: -1) }) {
                Image(systemName: "chevron.left")
                    .foregroundColor(.blue)
            }
                .accessibilityIdentifier("operativeMaterials.back")
            
            Spacer()
            
            Text(weekRangeString)
                .font(.headline)
            
            Spacer()
            
            Button(action: { changeWeek(by: 1) }) {
                Image(systemName: "chevron.right")
                    .foregroundColor(.blue)
            }
                .accessibilityIdentifier("operativeMaterials.chevronRight")
        }
        .padding()
    }
    
    private var weekCalendarView: some View {
        HStack(spacing: 8) {
            ForEach(weekDays, id: \.self) { date in
                Button(action: {
                    selectedDate = date
                }) {
                    VStack(spacing: 4) {
                        Text(dayName(for: date))
                            .font(.caption)
                            .fontWeight(.medium)
                        Text(dayNumber(for: date))
                            .font(.headline)
                        Text(monthName(for: date))
                            .font(.caption2)
                    }
                    .foregroundColor(isSelected(date) ? .white : .primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(isSelected(date) ? Color.blue : Color(.systemGray6))
                    .cornerRadius(8)
                }
                    .accessibilityIdentifier("operativeMaterials.row.\(date)")
            }
        }
        .padding(.horizontal)
    }
    
    private var materialsListView: some View {
        let dayMaterials = materialsForSelectedDate.sorted(by: { $0.addedAt > $1.addedAt })
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Materials for \(formattedDate(selectedDate))")
                    .font(.headline)
                Spacer()
                Button(action: {
                    showingAddMaterial = true
                }) {
                    Image(systemName: "plus.circle.fill")
                        .font(.title2)
                        .foregroundColor(.blue)
                }
                    .accessibilityIdentifier("operativeMaterials.plusCircleFill")
            }
            .padding(.horizontal)
            
            if dayMaterials.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "cube.box")
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)
                    Text("No materials added for this day")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    if !materials.isEmpty {
                        Text("(\(materials.count) total for this project — none on this day)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                        Text("Use the week arrows to find the week when those materials were booked.")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 40)
            } else {
                List {
                    ForEach(dayMaterials) { material in
                        MaterialItemRow(material: material)
                            .environmentObject(userStore)
                            .environmentObject(firebaseBackend)
                            .swipeActions(edge: .trailing, allowsFullSwipe: canManage(material)) {
                                if canManage(material) {
                                    Button(role: .destructive) {
                                        deleteMaterial(material)
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                        .disabled(!OfflinePolicy.isEnabled(.deleteMaterialLine, isOnline: smartCache.isOnline))
                                        .accessibilityIdentifier("operativeMaterials.row.\(material.id).delete")
                                }
                            }
                            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(.vertical)
        .alert("Could Not Delete Material", isPresented: $showingDeleteErrorAlert) {
            Button("OK", role: .cancel) { }
                .accessibilityIdentifier("operativeMaterials.ok")
        } message: {
            Text(deleteErrorMessage)
        }
    }

    /// Lines on the selected organisation day (the week strip is organisation days, rulebook §1).
    private var materialsForSelectedDate: [MaterialItem] {
        materials.filter { MaterialsDay.same($0.date, selectedDate) }
    }

    private func canManage(_ material: MaterialItem) -> Bool {
        materialCanBeManagedByCurrentUser(material, userStore: userStore, firebaseBackend: firebaseBackend)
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
                    if let idx = materials.firstIndex(where: { $0.id == material.id }) {
                        materials.remove(at: idx)
                    }
                    Feedback.saved(true)
                }
            } catch {
                await MainActor.run {
                    deleteErrorMessage = error.localizedDescription
                    showingDeleteErrorAlert = true
                    Feedback.saved(false)
                }
            }
        }
    }
    
    private func changeWeek(by weeks: Int) {
        MaterialsWeekNavigation.applyWeekDelta(weeks, currentWeek: &currentWeek, selectedDate: &selectedDate)
    }
    
    private var weekDays: [Date] {
        let calendar = OrganizationRulebookContext.calendar
        guard let weekStart = calendar.dateInterval(of: .weekOfYear, for: currentWeek)?.start else {
            return []
        }
        return (0..<7).compactMap { calendar.date(byAdding: .day, value: $0, to: weekStart) }
    }
    
    private func isSelected(_ date: Date) -> Bool {
        MaterialsDay.same(date, selectedDate)
    }
    
    private func dayName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeZone = OrganizationRulebookContext.timeZone
        formatter.dateFormat = "EEE"
        return formatter.string(from: date)
    }
    
    private func dayNumber(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeZone = OrganizationRulebookContext.timeZone
        formatter.dateFormat = "d"
        return formatter.string(from: date)
    }
    
    private func monthName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeZone = OrganizationRulebookContext.timeZone
        formatter.dateFormat = "MMM"
        return formatter.string(from: date)
    }
    
    private var weekRangeString: String {
        let calendar = OrganizationRulebookContext.calendar
        guard let weekStart = calendar.dateInterval(of: .weekOfYear, for: currentWeek)?.start,
              let weekEnd = calendar.date(byAdding: .day, value: 6, to: weekStart) else {
            return ""
        }
        let formatter = DateFormatter()
        formatter.timeZone = OrganizationRulebookContext.timeZone
        formatter.dateFormat = "d MMM"
        return "\(formatter.string(from: weekStart)) - \(formatter.string(from: weekEnd))"
    }
    
    private func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeZone = OrganizationRulebookContext.timeZone
        formatter.dateStyle = .medium
        return formatter.string(from: date)
    }
}

// MARK: - Material Item Row

struct MaterialItemRow: View {
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    
    let material: MaterialItem
    @State private var showingEditMaterial = false
    
    private var canManageMaterial: Bool {
        materialCanBeManagedByCurrentUser(material, userStore: userStore, firebaseBackend: firebaseBackend)
    }

    private var timeString: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = OrganizationRulebookContext.timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: material.addedAt)
    }

    private var shouldShowBookingTime: Bool {
        OrganizationRulebookContext.dayKey(material.date) == OrganizationRulebookContext.dayKey(material.addedAt)
    }

    /// Green when the line was added from 07:00 up to the organisation's material cut-off (RULEBOOK §4.7
    /// `resolveMaterialCutOffClock` / `materialCutOffClockMinutes`; it used to be a fixed 16:00 on the phone's clock).
    private var bookingTimeColor: Color {
        guard let cutOff = OrgMaterialCutOff.clockMinutes(
            stored: firebaseBackend.currentOrganization?.settings.materialCutOff,
            organizationLoaded: firebaseBackend.currentOrganization != nil
        ) else { return .secondary }
        let added = OrgMaterialCutOff.organizationMinuteOfDay(material.addedAt)
        return (added >= 7 * 60 && added < cutOff) ? .green : .red
    }
    
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(material.material)
                    .font(.body)
                    .fontWeight(.medium)
                // RULEBOOK 1.48.0 `materialLineText` ("2no 50m drums"); Size through `materialSizeText`.
                Text(material.quantityText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                let size = CanonicalBusinessEngine.materialSizeText(material.size).trimmingCharacters(in: .whitespacesAndNewlines)
                if !size.isEmpty {
                    Text("Size: \(size)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                
                // Show editedBy if material was edited, otherwise show addedBy
                if let editedBy = material.editedBy {
                    Text("Edited by \(editedBy)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else {
                    Text("Added by \(material.addedBy)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            Spacer()

            if shouldShowBookingTime {
                Text(timeString)
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(bookingTimeColor.opacity(0.15))
                    .foregroundColor(bookingTimeColor)
                    .cornerRadius(6)
            }
            
            if userStore.isOperativeMode() && !canManageMaterial {
                Image(systemName: "lock.fill")
                    .foregroundColor(.secondary)
                    .font(.body)
            } else {
                Button(action: {
                    guard canManageMaterial else { return }
                    showingEditMaterial = true
                }) {
                    Image(systemName: "pencil")
                        .foregroundColor(.blue)
                        .font(.body)
                }
                .accessibilityIdentifier("materialItem.edit")
                .buttonStyle(.borderless)
            }
        }
        .padding()
        .background(Color(.systemGray6))
        .cornerRadius(8)
        .sheet(isPresented: Binding(
            get: { showingEditMaterial && canManageMaterial },
            set: { showingEditMaterial = $0 }
        )) {
            EditMaterialView(material: material, isPresented: $showingEditMaterial)
                .environmentObject(userStore)
                .environmentObject(firebaseBackend)
        }
    }
}

// MARK: - Add Material View

struct AddMaterialView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var smartCache: SmartCacheService
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject var operativeStore: OperativeStore
    
    let project: Project
    let date: Date
    @Binding var isPresented: Bool
    
    @State private var materialEntries: [MaterialEntryForm] = []
    @State private var isSaving = false
    @State private var showingLateSubmissionAlert = false
    @State private var showingSaveErrorAlert = false
    @State private var saveErrorMessage = ""
    
    struct MaterialEntryForm: Identifiable {
        let id = UUID()
        var selectedDate: Date
        /// RULEBOOK 1.48.0: quantity, order unit and what is in one.
        var quantity = MaterialQuantityDraft.newLine
        var materialDescription: String = ""
        var size: String = ""

        init(selectedDate: Date) {
            self.selectedDate = selectedDate
        }
    }
    
    init(project: Project, date: Date, isPresented: Binding<Bool>) {
        self.project = project
        self.date = date
        self._isPresented = isPresented
        self._materialEntries = State(initialValue: [MaterialEntryForm(selectedDate: date)])
    }
    
    var body: some View {
        NavigationView {
            Form {
                Section("Material Entries") {
                    ForEach(materialEntries) { entry in
                        MaterialEntrySection(
                            entry: entry,
                            entries: $materialEntries
                        )
                    }
                    
                    Button(action: {
                        materialEntries.append(MaterialEntryForm(selectedDate: date))
                    }) {
                        HStack {
                            Image(systemName: "plus.circle.fill")
                            Text("Add Another Material")
                        }
                        .foregroundColor(.blue)
                    }
                        .accessibilityIdentifier("addMaterial.plusCircleFill")
                }
            }
            .navigationTitle("Add Materials")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") {
                        isPresented = false
                    }
                        .accessibilityIdentifier("addMaterial.cancel")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Submit All") {
                        handleSubmitAllTapped()
                    }
                    .accessibilityIdentifier("addMaterial.submitAll")
                    .disabled(materialEntries.allSatisfy { $0.materialDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } || isSaving
                        // RULEBOOK §2: material lines are online only (not in `OFFLINE_ACTIONS`).
                        || !OfflinePolicy.isEnabled(.saveMaterialLine, isOnline: smartCache.isOnline))
                }
            }
        }
        .alert("Material Time Check", isPresented: $showingLateSubmissionAlert) {
            Button("Book Materials") {
                saveAllMaterials()
            }
                .accessibilityIdentifier("addMaterial.bookMaterials")
            Button("Change Date", role: .cancel) { }
                .accessibilityIdentifier("addMaterial.changeDate")
        } message: {
            Text("Some materials are being added for today after the \(OrgMaterialCutOff.clockLabel(stored: firebaseBackend.currentOrganization?.settings.materialCutOff, organizationLoaded: firebaseBackend.currentOrganization != nil) ?? "material") cut-off. Continue or change the date.")
        }
        .alert("Could Not Save Materials", isPresented: $showingSaveErrorAlert) {
            Button("OK", role: .cancel) { }
                .accessibilityIdentifier("addMaterial.ok")
        } message: {
            Text(saveErrorMessage)
        }
    }

    private func handleSubmitAllTapped() {
        if hasTodayEntriesAfterCutoff() {
            showingLateSubmissionAlert = true
            return
        }
        saveAllMaterials()
    }

    /// Lines for today added once the organisation's material cut-off has passed (RULEBOOK §4.7
    /// `resolveMaterialCutOffClock` / `materialCutOffClockMinutes`, organisation zone). It used to be 16:00 on the
    /// phone's clock whatever the organisation set.
    private func hasTodayEntriesAfterCutoff() -> Bool {
        let now = Date()
        guard let cutOff = OrgMaterialCutOff.clockMinutes(
            stored: firebaseBackend.currentOrganization?.settings.materialCutOff,
            organizationLoaded: firebaseBackend.currentOrganization != nil
        ), OrgMaterialCutOff.organizationMinuteOfDay(now) >= cutOff else { return false }
        let todayKey = OrganizationRulebookContext.dayKey(now)
        return materialEntries.contains {
            OrganizationRulebookContext.dayKey($0.selectedDate) == todayKey &&
            !$0.materialDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
    
    private func saveAllMaterials() {
        let validEntries = materialEntries.filter { !$0.materialDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !validEntries.isEmpty else { return }
        // RULEBOOK 1.48.0 `materialQuantityError` / `materialContentError` for every new line.
        if let error = validEntries.lazy.compactMap({ $0.quantity.validationError(comparedWith: nil) }).first {
            saveErrorMessage = error
            showingSaveErrorAlert = true
            return
        }
        
        isSaving = true
        let addedBy = userStore.currentUser?.fullName ?? userStore.currentUser?.email ?? "Unknown User"
        // The organisation's day (RULEBOOK §1), as the calendar shows: a phone abroad saved the day before.
        let calendar = OrganizationRulebookContext.calendar
        
        Task {
            guard let organizationId = MaterialOfflineService.resolvedOrganizationId(firebaseBackend: firebaseBackend) else {
                await MainActor.run {
                    isSaving = false
                }
                return
            }
            
            var savedCount = 0
            var firstError: String?
            for entry in validEntries {
                let normalizedDate = calendar.startOfDay(for: entry.selectedDate)
                
                var material = MaterialItem(
                    quantity: entry.quantity.quantity ?? 1,
                    unit: .number,
                    material: entry.materialDescription.trimmingCharacters(in: .whitespacesAndNewlines),
                    addedBy: addedBy,
                    addedByUserId: firebaseBackend.currentUser?.uid,
                    projectId: project.id,
                    date: normalizedDate,
                    size: entry.size.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? nil
                        : entry.size.trimmingCharacters(in: .whitespacesAndNewlines)
                )
                // RULEBOOK 1.48.0: the rulebook writer writes the old `unit` / length fields from the order unit.
                entry.quantity.apply(to: &material)
                
                do {
                    _ = try await MaterialOfflineService.saveMaterial(
                        material,
                        organizationId: organizationId,
                        firebaseBackend: firebaseBackend,
                        isOnline: smartCache.isOnline
                    )
                    savedCount += 1
                    print("✅ Material saved: \(material.material) for date: \(normalizedDate)")
                    let managerEmails = Set(project.managerIds.compactMap { id in
                        operativeStore.managers.first(where: { $0.id == id })?.email
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                            .lowercased()
                    }.filter { !$0.isEmpty })
                    let managerUserIds = userStore.organizationUsers
                        .filter { managerEmails.contains($0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
                        .map(\.id)
                    // RULEBOOK §13: `materialOrderRecipients` (the job's managers), then `excludeActor` in the service.
                    let rulebookRecipients = MaterialOrderRecipientsRulebook.recipientUserIds(
                        jobManagerIds: project.managerIds.map(\.uuidString),
                        managers: operativeStore.managers,
                        accounts: userStore.organizationUsers,
                        adder: userStore.currentUser,
                        adderUserId: material.addedByUserId
                    )
                    // The line is saved: its notices go on their own, as in the catalogue sheet, and hold up neither the next
                    // line nor the page.
                    let notifier = notificationService
                    let projectId = project.id
                    let siteName = project.siteName
                    let isSmallWorks = project.isSmallWorksDocument
                    let materialName = material.material
                    let addedByUserId = material.addedByUserId
                    Task {
                        await notifier.notifyMaterialAdded(
                            projectId: projectId,
                            siteName: siteName,
                            materialName: materialName,
                            addedByName: addedBy,
                            addedByUserId: addedByUserId,
                            extraRecipientUserIds: managerUserIds,
                            rulebookRecipientUserIds: rulebookRecipients,
                            isSmallWorks: isSmallWorks,
                            inOrganizationId: organizationId
                        )
                    }
                } catch {
                    logAndReportError("❌ Error saving material: \(error.localizedDescription)")
                    if firstError == nil {
                        firstError = error.localizedDescription
                    }
                }
            }
            
            await MainActor.run {
                isSaving = false
                if savedCount > 0 {
                    isPresented = false
                    let bookingDayIntervals = validEntries.map {
                        calendar.startOfDay(for: $0.selectedDate).timeIntervalSince1970
                    }
                    NotificationCenter.default.post(
                        name: NSNotification.Name("reloadMaterials"),
                        object: nil,
                        userInfo: ["materialBookingDayIntervals": bookingDayIntervals]
                    )
                } else {
                    saveErrorMessage = firstError ?? "No materials were saved."
                    showingSaveErrorAlert = true
                }
                // One haptic for the batch; follows the sheet (any line saved = dismissed as saved).
                Feedback.saved(savedCount > 0)
            }
        }
    }
}

// MARK: - Material Entry Section

private struct MaterialEntrySection: View {
    let entry: AddMaterialView.MaterialEntryForm
    @Binding var entries: [AddMaterialView.MaterialEntryForm]
    
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Material Entry")
                    .font(.headline)
                Spacer()
                if entries.count > 1 {
                    Button(action: {
                        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                            entries.remove(at: index)
                        }
                    }) {
                        Image(systemName: "minus.circle.fill")
                            .font(.title2)
                            .foregroundColor(.red)
                            .contentShape(Rectangle())
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityIdentifier("materialEntrySection.minusCircleFill")
                    .buttonStyle(.borderless)
                }
            }
            
            DatePicker("Date", selection: Binding(
                get: { entry.selectedDate },
                set: { newValue in
                    if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                        entries[index].selectedDate = newValue
                    }
                }
            ), displayedComponents: .date)
            .closesCalendarOnDayPick(entry.selectedDate)
            .environment(\.calendar, OrganizationRulebookContext.calendar)
            .environment(\.timeZone, OrganizationRulebookContext.timeZone)
            .accessibilityIdentifier("materialEntrySection.date")
            .datePickerStyle(.compact)
            
            // RULEBOOK 1.48.0: quantity, order unit and "What's in one" (replaces Type + Length + Length unit).
            MaterialsOrderUnitRow(draft: Binding(
                get: { entry.quantity },
                set: { newValue in
                    if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                        entries[index].quantity = newValue
                    }
                }
            ))
                .accessibilityIdentifier("materialEntrySection.quantity")

            TextField("Material Description", text: Binding(
                get: { entry.materialDescription },
                set: { newValue in
                    if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                        entries[index].materialDescription = newValue
                    }
                }
            ), axis: .vertical)
            .accessibilityIdentifier("materialEntrySection.materialDescription")
            .lineLimit(3...6)

            TextField("Size (optional)", text: Binding(
                get: { entry.size },
                set: { newValue in
                    if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                        entries[index].size = newValue
                    }
                }
            ))
                .accessibilityIdentifier("materialEntrySection.sizeOptional")
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Week strip keeps `selectedDate` in the visible week (shared by operative + admin views)

enum MaterialsWeekNavigation {
    /// Moving the week arrows used to update only `currentWeek`, so the list still filtered an old day while the strip showed another week.
    static func applyWeekDelta(_ weeks: Int, currentWeek: inout Date, selectedDate: inout Date) {
        let calendar = OrganizationRulebookContext.calendar
        guard let anchor = calendar.date(byAdding: .weekOfYear, value: weeks, to: currentWeek) else { return }
        guard let oldWeekStart = calendar.dateInterval(of: .weekOfYear, for: currentWeek)?.start,
              let newWeekStart = calendar.dateInterval(of: .weekOfYear, for: anchor)?.start else { return }
        let rawOffset = calendar.dateComponents([.day], from: oldWeekStart, to: calendar.startOfDay(for: selectedDate)).day ?? 0
        let dayOffset = max(0, min(6, rawOffset))
        currentWeek = anchor
        selectedDate = calendar.date(byAdding: .day, value: dayOffset, to: newWeekStart) ?? newWeekStart
    }
}

