//
//  SelectOperativesView.swift
//  Project Planner
//

import SwiftUI

struct SelectOperativesView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var projectStore: ProjectStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var holidayStore: HolidayStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend

    @Binding var selectedOperatives: Set<UUID>
    let people: [ScheduleBookablePerson]
    let selectedDates: Set<Date>
    let bulkChoice: OperativeDayBookingChoice
    let projectId: UUID
    let excludingBookingIds: Set<UUID>
    @Binding var acknowledgedConflictIds: Set<String>
    @Binding var struckConflictIds: Set<String>
    @Binding var expandedPersonIds: Set<UUID>
    /// RULEBOOK 1.41.0 §5: rows where Replace was chosen (they are acknowledged too).
    @Binding var replacedConflictIds: Set<String>

    @State private var searchText = ""
    /// Memo for `multiPersonBlocks` (RULEBOOK 1.60.0).
    @State private var multiPersonBlockCache = MultiPersonBlockCache()
    @State private var selectedFilter: AvailabilityFilter = .all
    @State private var tradeFilterPreset: String? = nil

    enum AvailabilityFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case available = "Available"
        case onThisJob = "On this job"
        case annualLeave = "Annual Leave"

        var id: String { rawValue }
    }

    private var policy: OrgPayrollTimePolicy {
        firebaseBackend.currentOrganization?.settings.payrollTimePolicy ?? .default
    }

    /// RULEBOOK 1.60.0 §5 (owner request 17 Nov): more than one person selected, anyone already booked on a selected
    /// day is named and must be removed (`multiPersonBookingBlocks`). One person keeps the ✓ / ✕ / Replace rows.
    private var multiPersonBlocks: [RulebookMultiPersonBlock]? {
        // Memoised per selection, dates and data version (the body reads this on every redraw).
        let key = [
            selectedOperatives.map(\.uuidString).sorted().joined(separator: ","),
            selectedDates.map { CanonicalBusinessEngine.bookingDayKey($0) }.sorted().joined(separator: ","),
            "\(bookingStore.revision)", "\(managerScheduleStore.revision)", "\(operativeStore.revision)",
            "\(userStore.organizationUsers.count)", "\(people.count)",
        ].joined(separator: "|")
        return multiPersonBlockCache.value(for: key) { MultiPersonBookingCheck.scheduleBlocks(
            people: people,
            selected: selectedOperatives,
            dates: selectedDates,
            operativeBookings: bookingStore.bookings,
            managerBookings: managerScheduleStore.managerSiteBookings,
            users: userStore.organizationUsers,
            operatives: operativeStore.allOperatives,
            excludingBookingIds: excludingBookingIds
        ) }
    }

    private var canSave: Bool {
        guard !selectedDates.isEmpty else { return false }
        guard multiPersonBlocks?.isEmpty == true else { return false }
        return ScheduleBookingConflictEngine.allActionableRowsResolved(
            people: people,
            selectedOperativeIds: selectedOperatives,
            selectedDates: selectedDates,
            choice: bulkChoice,
            projectId: projectId,
            projectStore: projectStore,
            bookingStore: bookingStore,
            managerScheduleStore: managerScheduleStore,
            holidayStore: holidayStore,
            policy: policy,
            excludingBookingIds: excludingBookingIds,
            manuallyExcludedDaysByOperative: manuallyExcludedDaysByOperative,
            acknowledgedRowIds: acknowledgedConflictIds,
            struckRowIds: struckConflictIds
        )
    }

    /// RULEBOOK 1.16.0 §5, §9: no day is dropped without asking. Approved leave is a purple row (`bookingLeaveConflicts`)
    /// the booker ticks or drops like every other conflict, so nothing is excluded up front.
    private var manuallyExcludedDaysByOperative: [UUID: Set<Date>] {
        [:]
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !people.isEmpty {
                    OperativeSearchBar(text: $searchText)
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                    Picker("Filter", selection: $selectedFilter) {
                        ForEach(AvailabilityFilter.allCases) { filter in
                            Text(filter.rawValue).tag(filter)
                        }
                    }
                    .accessibilityIdentifier("selectOperatives.filter")
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    Picker("Trade", selection: $tradeFilterPreset) {
                        Text("All trades").tag(Optional<String>.none)
                        ForEach(StaffTradeType.pickerCases) { trade in
                            Text(trade.rawValue).tag(Optional(trade.rawValue))
                        }
                    }
                    .accessibilityIdentifier("selectOperatives.trade")
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                }

                if let blocks = multiPersonBlocks, !blocks.isEmpty {
                    MultiPersonBookingBlocksView(blocks: blocks) { personKey in
                        if let id = UUID(uuidString: personKey) {
                            selectedOperatives.remove(id)
                            expandedPersonIds.remove(id)
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 8)
                } else if multiPersonBlocks == nil {
                    Text("Couldn't check who is already booked — try again.")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.red)
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                }

                if operativeStore.isLoading {
                    ProgressView("Loading people…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filteredPeople.isEmpty {
                    emptyState
                } else {
                    List(filteredPeople) { person in
                        SchedulePersonSelectionRow(
                            person: person,
                            isSelected: selectedOperatives.contains(person.operativeId),
                            summary: personSummary(person),
                            isExpanded: expandedPersonIds.contains(person.operativeId),
                            onToggleSelect: { toggleSelection(person) },
                            onToggleExpand: { toggleExpand(person.operativeId) },
                            onAcknowledge: { rowId in
                                acknowledgedConflictIds.insert(rowId)
                                struckConflictIds.remove(rowId)
                                replacedConflictIds.remove(rowId)
                            },
                            onStrike: { rowId in
                                struckConflictIds.insert(rowId)
                                acknowledgedConflictIds.remove(rowId)
                                replacedConflictIds.remove(rowId)
                            },
                            acknowledgedIds: acknowledgedConflictIds,
                            struckIds: struckConflictIds,
                            replacedIds: replacedConflictIds,
                            onReplace: { rowId in
                                // A Replace books the day, so the row counts as acknowledged as well.
                                replacedConflictIds.insert(rowId)
                                acknowledgedConflictIds.insert(rowId)
                                struckConflictIds.remove(rowId)
                            }
                        )
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            PPColor.card,
                            in: RoundedRectangle(cornerRadius: PPMetrics.rowCardRadius, style: .continuous)
                        )
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                }
            }
            .background(PPColor.page.ignoresSafeArea())
            .navigationTitle("Select people")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(action: { dismiss() }) {
                        Image(systemName: "chevron.left")
                            .fontWeight(.semibold)
                            .foregroundStyle(.white)
                    }
                        .accessibilityLabel("Back")
                        .accessibilityIdentifier("selectOperatives.back")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Save") { dismiss() }
                        .accessibilityIdentifier("selectOperatives.save")
                        .fontWeight(.semibold)
                        .foregroundStyle(canSave ? Color.white : PPColor.onNavySecondary)
                        .disabled(!canSave)
                }
            }
        }
        .onAppear {
            guard let earliest = selectedDates.min() else { return }
            guard firebaseBackend.noteScheduleNeedsDate(earliest) else { return }
            bookingStore.loadData()
            managerScheduleStore.loadData(force: true)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "person.2.slash")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("No matching people")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("Try a different filter or add staff in Manage Users.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private func personSummary(_ person: ScheduleBookablePerson) -> SchedulePersonConflictSummary? {
        ScheduleBookingConflictEngine.summarizePerson(
            person: person,
            selectedDates: selectedDates,
            isSelected: selectedOperatives.contains(person.operativeId),
            choice: bulkChoice,
            projectId: projectId,
            projectStore: projectStore,
            bookingStore: bookingStore,
            managerScheduleStore: managerScheduleStore,
            holidayStore: holidayStore,
            policy: policy,
            excludingBookingIds: excludingBookingIds,
            manuallyExcludedDays: manuallyExcludedDaysByOperative[person.operativeId] ?? [],
            acknowledgedRowIds: acknowledgedConflictIds,
            struckRowIds: struckConflictIds
        )
    }

    private func toggleSelection(_ person: ScheduleBookablePerson) {
        if selectedOperatives.contains(person.operativeId) {
            selectedOperatives.remove(person.operativeId)
            expandedPersonIds.remove(person.operativeId)
        } else {
            selectedOperatives.insert(person.operativeId)
            if let summary = personSummary(person), summary.triangle != .none {
                expandedPersonIds.insert(person.operativeId)
            }
        }
    }

    private func toggleExpand(_ operativeId: UUID) {
        if expandedPersonIds.contains(operativeId) {
            expandedPersonIds.remove(operativeId)
        } else {
            expandedPersonIds.insert(operativeId)
        }
    }

    private var filteredPeople: [ScheduleBookablePerson] {
        let filteredBySegment = people.filter { person in
            let summary = personSummary(person)
            switch selectedFilter {
            case .all:
                return true
            case .available:
                if selectedOperatives.contains(person.operativeId) { return true }
                return summary?.effectiveSelectedDates.isEmpty != false && summary?.rows.isEmpty != false
            case .onThisJob:
                return person.hasPastBookingOnProject
            case .annualLeave:
                return summary?.rows.contains(where: { $0.kind == .approvedAnnualLeave || $0.kind == .pendingAnnualLeave }) == true
            }
        }

        let tradeFiltered: [ScheduleBookablePerson]
        if let fp = tradeFilterPreset?.trimmingCharacters(in: .whitespacesAndNewlines), !fp.isEmpty {
            tradeFiltered = filteredBySegment.filter { $0.tradeLabel == fp || $0.tradeLabel.contains(fp) }
        } else {
            tradeFiltered = filteredBySegment
        }

        if searchText.isEmpty { return tradeFiltered }
        return tradeFiltered.filter {
            $0.name.localizedCaseInsensitiveContains(searchText) ||
            $0.email.localizedCaseInsensitiveContains(searchText) ||
            $0.roleLabel.localizedCaseInsensitiveContains(searchText) ||
            $0.tradeLabel.localizedCaseInsensitiveContains(searchText)
        }
    }
}

// MARK: - Row

private struct SchedulePersonSelectionRow: View {
    let person: ScheduleBookablePerson
    let isSelected: Bool
    let summary: SchedulePersonConflictSummary?
    let isExpanded: Bool
    let onToggleSelect: () -> Void
    let onToggleExpand: () -> Void
    let onAcknowledge: (String) -> Void
    let onStrike: (String) -> Void
    let acknowledgedIds: Set<String>
    let struckIds: Set<String>
    var replacedIds: Set<String> = []
    var onReplace: ((String) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                // Owner request 11 Nov (1.39.0, UI only): the whole tile selects / deselects — the circle, the name and
                // the space beside them are one button; the conflicts chevron stays its own button.
                Button(action: onToggleSelect) {
                    HStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .stroke(isSelected ? Color.theme.primary : Color.gray.opacity(0.3), lineWidth: 2)
                                .frame(width: 24, height: 24)
                            if isSelected {
                                Circle()
                                    .fill(Color.theme.primary)
                                    .frame(width: 16, height: 16)
                            }
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(person.name)
                                    .font(.headline)
                                    .foregroundStyle(.primary)
                                Text(person.roleLabel)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(PPColor.well)
                                    .clipShape(Capsule())
                                if let summary, summary.triangle != .none {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundStyle(summary.triangle == .red ? .red : .orange)
                                }
                            }
                            Text(person.email)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                            if person.tradeLabel != "—" {
                                Text(person.tradeLabel)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if isSelected, let summary, !summary.droppedApprovedLeaveDates.isEmpty {
                                Text("Dropped from booking: \(summary.droppedApprovedLeaveDates.map { ScheduleConflictRow.dayTitle($0) }.joined(separator: ", "))")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("schedulePersonSelection.button")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                if let summary, !summary.rows.isEmpty {
                    Button(action: onToggleExpand) {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel(isExpanded ? "Hide booking conflicts" : "Show booking conflicts")
                    .accessibilityIdentifier("schedulePersonSelection.chevronUp")
                    .buttonStyle(.plain)
                }
            }

            if isExpanded, let summary {
                VStack(alignment: .leading, spacing: 6) {
                    // RULEBOOK 1.16.0 `BOOKING_CONFLICTS_HEADING`: orange double bookings, purple annual leave.
                    Text(CanonicalBusinessEngine.bookingConflictsHeading)
                        .font(.caption.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    BookingConflictLegend()
                    ForEach(summary.rows) { row in
                        ScheduleConflictRowView(
                            row: row,
                            personName: person.name,
                            isAcknowledged: acknowledgedIds.contains(row.id),
                            isStruck: struckIds.contains(row.id),
                            onAcknowledge: { onAcknowledge(row.id) },
                            onStrike: { onStrike(row.id) },
                            isReplaced: replacedIds.contains(row.id),
                            onReplace: onReplace.map { action in { action(row.id) } }
                        )
                    }
                }
                .padding(.leading, 34)
            }
        }
        .padding(.vertical, 4)
    }
}

struct OperativeSearchBar: View {
    @Binding var text: String

    var body: some View {
        HStack {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search by name, email, or trade", text: $text)
                .accessibilityIdentifier("operativeSearchBar.searchByNameEmailOrTrade")
                .textFieldStyle(.plain)
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                    .accessibilityLabel("Clear search")
                    .accessibilityIdentifier("operativeSearchBar.clear")
            }
        }
        .padding(10)
        .background(PPColor.card)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
