//
//  SubcontractorBookingEditSheet.swift
//  Project Planner
//

import SwiftUI

/// The hours of a sub contractor booking on Edit booking (RULEBOOK 1.160.0 §4.3): a start and a finish, no slot chips and
/// no unpaid break. Every save wrote custom hours, so an untouched Full day went from 1.00 to 1.06 days on the Weekly
/// report and an AM from 0.5 to 1.06.
enum SubcontractorBookingHoursEdit {
    /// What the sheet opens on. An AM or PM booking with no times of its own opens on its own half of its day, as on the
    /// website (`editSlotOpenedTimes`); it opened on the whole day (24 Dec, fault 5). Every other booking opens as before.
    static func openingChoice(for booking: SubcontractorBooking, policy: OrgPayrollTimePolicy) -> OperativeDayBookingChoice {
        var choice = OperativeDayBookingChoice(
            timeSlot: booking.timeSlot,
            workStartTime: booking.workStartTime,
            workEndTime: booking.workEndTime,
            isBreakRemoved: true,
            otMultiplierOverride: nil
        )
        let hasOwnTimes = [booking.workStartTime, booking.workEndTime].allSatisfy {
            !($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        guard booking.timeSlot == .morning || booking.timeSlot == .afternoon, !hasOwnTimes,
              let half = CanonicalBusinessEngine.editSlotOpenedTimes(
                  storedTimeSlot: booking.timeSlot.rawValue,
                  workStartTime: nil,
                  workEndTime: nil,
                  on: booking.date,
                  fallbackPolicy: policy
              ),
              // The wheels go in quarter hours; a half they cannot show opens as before.
              BookingHMTimePickerSupport.parse(half.start) != nil,
              BookingHMTimePickerSupport.parse(half.end) != nil else { return choice }
        choice.workStartTime = half.start
        choice.workEndTime = half.end
        return choice
    }

    /// `booking` with the hours on Save (`editHoursOnlySave`): untouched wheels keep its slot, times and break.
    static func edited(
        _ booking: SubcontractorBooking,
        start: String,
        end: String,
        openedTimes: (start: String, end: String)
    ) -> SubcontractorBooking {
        var updated = booking
        let answer = CanonicalBusinessEngine.editHoursOnlySave(
            start: start,
            end: end,
            openedTimes: openedTimes,
            stored: RulebookEditSlotStored(
                collection: "bookings",
                timeSlot: booking.timeSlot.rawValue,
                workStartTime: booking.workStartTime,
                workEndTime: booking.workEndTime,
                isBreakRemoved: booking.isBreakRemoved
            )
        )
        if let hours = answer {
            guard hours.hoursChanged else { return booking }
            updated.timeSlot = TimeSlot.fromStored(hours.timeSlot) ?? .customHours
            updated.workStartTime = hours.workStartTime
            updated.workEndTime = hours.workEndTime
            updated.isBreakRemoved = hours.isBreakRemoved
        } else if start != openedTimes.start || end != openedTimes.end {
            // The script did not answer: only a change on the wheels is custom hours.
            updated.timeSlot = .customHours
            updated.workStartTime = start
            updated.workEndTime = end
            updated.isBreakRemoved = true
        }
        return updated
    }
}

struct SubcontractorBookingEditSheet: View {
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var subcontractorStore: SubcontractorStore
    let booking: SubcontractorBooking
    /// RULEBOOK 1.33.0 §2: deleting a subcontractor booking is online only (`booking.delete_subcontractor`); the
    /// presenter passes the offline message, nil when online.
    var deleteDisabledReason: String?
    let onDismiss: () -> Void

    @State private var isSaving = false
    /// Why the save did not happen, shown before the sheet closes.
    @State private var saveRefusalMessage: String?
    @State private var selectedContactIds: Set<UUID>

    init(booking: SubcontractorBooking, deleteDisabledReason: String? = nil, onDismiss: @escaping () -> Void) {
        self.booking = booking
        self.deleteDisabledReason = deleteDisabledReason
        self.onDismiss = onDismiss
        _selectedContactIds = State(initialValue: Set(booking.bookedContactIds))
    }

    /// RULEBOOK 1.33.0 §2 `bookingRemoveAction`: Delete only for the people who may delete this booking.
    private var removeAction: (() -> Void)? {
        guard JobAccessContext.bookingRemoveAction(collection: "subcontractorBookings", projectId: booking.storedProjectId) == "delete" else {
            return nil
        }
        return { deleteBooking() }
    }

    private var payrollTimePolicy: OrgPayrollTimePolicy {
        firebaseBackend.currentOrganization?.settings.payrollTimePolicy ?? .default
    }

    private var subcontractor: Subcontractor? {
        subcontractorStore.subcontractors.first { $0.id == booking.subcontractorId }
    }

    private var subName: String {
        subcontractor?.name ?? "Subcontractor"
    }

    /// What the sheet opens on.
    private var initialChoice: OperativeDayBookingChoice {
        SubcontractorBookingHoursEdit.openingChoice(for: booking, policy: payrollTimePolicy)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let subcontractor, !subcontractor.contacts.isEmpty {
                bookedOperativesSection(subcontractor: subcontractor)
                Divider()
            }
            OperativeCustomHoursSheet(
                policy: payrollTimePolicy,
                title: "Edit booking",
                subtitle: booking.date.formatted(date: .abbreviated, time: .omitted),
                headerName: subName,
                headerInitials: PlannerUIInitials.from(subName),
                allowsOtMultiplierOverride: false,
                showsBreakControls: false,
                showsBreakdown: false,
                showsFooterNote: false,
                forceSolidBlueTimeline: true,
                initialChoice: initialChoice,
                onSave: { start, end, _, _ in
                    saveBooking(start: start, end: end)
                },
                onCancel: onDismiss,
                onDelete: removeAction,
                deleteDisabledReason: deleteDisabledReason
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .bookingNotSavedAlert($saveRefusalMessage)
        // The sheet closes after a refused save, as before, once the message is read.
        .onChange(of: saveRefusalMessage) { old, new in
            if old != nil, new == nil { onDismiss() }
        }
    }

    @ViewBuilder
    private func bookedOperativesSection(subcontractor: Subcontractor) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Operatives on site")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            Text("Select who from \(subcontractor.name) is booked. Leave none selected for firm-wide attendance.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            ForEach(subcontractor.contacts) { contact in
                Button {
                    if selectedContactIds.contains(contact.id) {
                        selectedContactIds.remove(contact.id)
                    } else {
                        selectedContactIds.insert(contact.id)
                    }
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(contact.name)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.primary)
                            if !contact.email.isEmpty {
                                Text(contact.email)
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        Image(systemName: selectedContactIds.contains(contact.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selectedContactIds.contains(contact.id) ? Color.purple : Color.secondary)
                    }
                    .padding(10)
                    .background(Color(.systemGray6))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .accessibilityIdentifier("subcontractorBookingEdit.row.\(contact.id).bookedOperativesSection")
                .accessibilityAddTraits(selectedContactIds.contains(contact.id) ? .isSelected : [])
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemGroupedBackground))
    }

    private func saveBooking(start: String, end: String) {
        if isSaving { return }
        isSaving = true
        // The sheet is given no day, so it opens on today's working hours (its own default).
        let openedTimes = OperativeCustomHoursSheet.openingTimes(
            policy: payrollTimePolicy,
            referenceDay: Date(),
            initialChoice: initialChoice
        )
        var updated = SubcontractorBookingHoursEdit.edited(booking, start: start, end: end, openedTimes: openedTimes)
        updated.bookedContactIds = Array(selectedContactIds)
        updated.updatedAt = Date()
        Feedback.prepare()
        Task {
            let result = await subcontractorStore.saveBooking(updated)
            await MainActor.run {
                isSaving = false
                Feedback.play(result, success: .bookingEdited)
                if case .refused(let message) = result {
                    saveRefusalMessage = message
                } else {
                    onDismiss()
                }
            }
        }
    }

    private func deleteBooking() {
        if isSaving { return }
        isSaving = true
        Task {
            await subcontractorStore.deleteBooking(booking)
            await MainActor.run {
                isSaving = false
                if !subcontractorStore.bookings.contains(where: { $0.id == booking.id }) {
                    onDismiss()
                    Feedback.play(.bookingDeleted)
                } else {
                    // Still here: refused (subcontractor deletes are online only and never queued).
                    Feedback.play(.actionRefused)
                }
            }
        }
    }
}
