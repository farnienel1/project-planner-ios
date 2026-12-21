//
//  BookingConflictRowsView.swift
//  Project Planner
//
//  Rulebook 1.16.0 §5, §9: one conflict list for the booking flows (web `BookingConflictRows`). Double bookings
//  are orange, annual leave purple (`bookingLeaveConflicts`); pending leave is shown softer. Each row is ticked
//  (book anyway) or ✕ (drop that day for that person); the flow saves only when every row is one or the other, and
//  dropping every day saves nothing. Layout only: the rows come from the rulebook.
//

import Combine
import SwiftUI

enum BookingConflictDecision: Equatable {
    case confirm
    case drop
    /// RULEBOOK 1.41.0 §5: save this booking and remove the overlapping ones (`BookingConflictItem.replace`) in one batch.
    case replace
}

/// RULEBOOK 1.41.0: what the booker chose on the conflict list — dropped `personKey|dayKey` pairs and, per pair, the
/// bookings Replace removes.
struct BookingConflictChoices: Equatable {
    var dropped: Set<String> = []
    var replaced: [String: [RulebookBookingReplaceRef]] = [:]

    /// Every booking to replace (single-booking flows).
    var allReplaced: [RulebookBookingReplaceRef] { replaced.keys.sorted().flatMap { replaced[$0] ?? [] } }
}

struct BookingConflictItem: Identifiable, Hashable {
    enum Kind: String, Hashable {
        case doubleBooking = "double_booking"
        case annualLeave = "annual_leave"
    }

    /// `personKey|dayKey|kind` (web `conflictRowKey`).
    let id: String
    /// The id the flow books this person under.
    let personKey: String
    let dayKey: String
    let kind: Kind
    let personName: String
    let dayLabel: String
    let detail: String
    /// Annual leave only: pending leave is shown softer.
    let pending: Bool
    /// Double booking only (RULEBOOK 1.41.0): the bookings Replace removes, set only when `bookingReplaceOffer` offers it.
    var replace: [RulebookBookingReplaceRef]? = nil

    var personDayKey: String { "\(personKey)|\(dayKey)" }

    static func key(personKey: String, dayKey: String, kind: Kind) -> String {
        "\(personKey)|\(dayKey)|\(kind.rawValue)"
    }

    /// A purple row from a `bookingLeaveConflicts` result.
    static func leave(_ row: BookingLeaveConflict, personName: String) -> BookingConflictItem {
        BookingConflictItem(
            id: key(personKey: row.personId, dayKey: row.dayKey, kind: .annualLeave),
            personKey: row.personId,
            dayKey: row.dayKey,
            kind: .annualLeave,
            personName: personName,
            dayLabel: dayLabel(row.dayKey),
            detail: row.detail,
            pending: row.isPending
        )
    }

    /// An orange double-booking row (web `BookingConflictRows` "Already booked"): the same component and decisions as
    /// the leave rows.
    static func doubleBooking(
        personKey: String,
        dayKey: String,
        personName: String,
        detail: String,
        replace: [RulebookBookingReplaceRef]? = nil
    ) -> BookingConflictItem {
        BookingConflictItem(
            id: key(personKey: personKey, dayKey: dayKey, kind: .doubleBooking),
            personKey: personKey,
            dayKey: dayKey,
            kind: .doubleBooking,
            personName: personName,
            dayLabel: dayLabel(dayKey),
            detail: detail,
            pending: false,
            replace: replace
        )
    }

    /// "Tue 4 Nov" in the organisation zone.
    static func dayLabel(_ dayKey: String) -> String {
        guard let date = OrganizationRulebookContext.date(fromDayKey: dayKey) else { return dayKey }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = OrganizationRulebookContext.timeZone
        formatter.dateFormat = "EEE d MMM"
        return formatter.string(from: date)
    }
}

enum BookingConflictResolution {
    /// True when every row is ticked, dropped or (1.41.0) replaced where Replace is offered (web `conflictsResolved`).
    static func resolved(_ rows: [BookingConflictItem], decisions: [String: BookingConflictDecision]) -> Bool {
        rows.allSatisfy { row in
            switch decisions[row.id] {
            case .confirm, .drop: return true
            case .replace: return !(row.replace ?? []).isEmpty
            case nil: return false
            }
        }
    }

    /// RULEBOOK 1.41.0: per `personKey|dayKey`, the bookings to replace (web `replacedPersonDays`).
    static func replacedPersonDays(_ rows: [BookingConflictItem], decisions: [String: BookingConflictDecision]) -> [String: [RulebookBookingReplaceRef]] {
        var out: [String: [RulebookBookingReplaceRef]] = [:]
        for row in rows where decisions[row.id] == .replace {
            guard let refs = row.replace, !refs.isEmpty else { continue }
            out[row.personDayKey, default: []].append(contentsOf: refs)
        }
        return out
    }

    static func choices(_ rows: [BookingConflictItem], decisions: [String: BookingConflictDecision]) -> BookingConflictChoices {
        BookingConflictChoices(dropped: droppedPersonDays(rows, decisions: decisions), replaced: replacedPersonDays(rows, decisions: decisions))
    }

    /// `personKey|dayKey` pairs the booker dropped (web `droppedPersonDays`).
    static func droppedPersonDays(_ rows: [BookingConflictItem], decisions: [String: BookingConflictDecision]) -> Set<String> {
        Set(rows.filter { decisions[$0.id] == .drop }.map(\.personDayKey))
    }
}

/// The heading, legend and rows with ✓ / ✕.
struct BookingConflictRowsView: View {
    let rows: [BookingConflictItem]
    @Binding var decisions: [String: BookingConflictDecision]
    var showHeading = true

    var body: some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if showHeading {
                    Text(CanonicalBusinessEngine.bookingConflictsHeading)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(ProjectWorksRevampColors.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    BookingConflictLegend()
                }
                ForEach(rows) { row in
                    BookingConflictRowView(row: row, decision: decisions[row.id]) { decision in
                        decisions[row.id] = decision
                    }
                }
            }
        }
    }
}

struct BookingConflictLegend: View {
    var body: some View {
        HStack(spacing: 12) {
            legendDot(ProjectWorksRevampColors.clashOrange, "Already booked")
            legendDot(ProjectWorksRevampColors.leavePurple, "Annual leave")
        }
        .font(.system(size: 11))
        .foregroundStyle(ProjectWorksRevampColors.muted)
    }

    private func legendDot(_ color: Color, _ title: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 9, height: 9)
            Text(title)
        }
    }
}

struct BookingConflictRowView: View {
    let row: BookingConflictItem
    let decision: BookingConflictDecision?
    let onDecide: (BookingConflictDecision) -> Void
    /// RULEBOOK §2: whether Replace may be used now (`booking.replace`; 1.86.0 allowed offline — queued). Read from the
    /// packed table, so an older script still disables it offline with the standard message.
    var isOnline: Bool = SmartCacheService.lastKnownOnline

    private var isLeave: Bool { row.kind == .annualLeave }
    private var tone: Color { isLeave ? ProjectWorksRevampColors.leavePurple : ProjectWorksRevampColors.clashOrange }
    private var tint: Color { isLeave ? ProjectWorksRevampColors.leavePurpleTint : ProjectWorksRevampColors.clashOrangeTint }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Circle().fill(tone).frame(width: 9, height: 9).padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(row.personName) · \(row.dayLabel)")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(decision == .drop ? ProjectWorksRevampColors.muted : ProjectWorksRevampColors.ink)
                    .strikethrough(decision == .drop)
                Text(row.detail + decisionSuffix)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(decision == .drop ? ProjectWorksRevampColors.muted : tone)
                if row.kind == .doubleBooking, row.replace != nil, !replaceEnabled {
                    // RULEBOOK §2: shown only while the packed table says Replace is online only (before 1.86.0).
                    Label(OfflinePolicy.onlineOnlyMessage, systemImage: "wifi.slash")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("bookingConflict.\(row.id).replaceOffline")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 8) {
                decisionButton(symbol: "xmark", color: .red, selected: decision == .drop, label: "Drop \(row.dayLabel) for \(row.personName)") {
                    onDecide(.drop)
                }
                .accessibilityIdentifier("bookingConflict.\(row.id).drop")
                if row.kind == .doubleBooking, row.replace != nil {
                    replaceButton
                }
                decisionButton(symbol: "checkmark", color: ProjectWorksRevampColors.blueFill, selected: decision == .confirm, label: "Confirm \(row.dayLabel) for \(row.personName)") {
                    onDecide(.confirm)
                }
                .accessibilityIdentifier("bookingConflict.\(row.id).confirm")
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(decision == .drop ? ProjectWorksRevampColors.surface : tint)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(decision == nil ? tone : ProjectWorksRevampColors.border, lineWidth: 1)
        )
        .opacity(isLeave && row.pending && decision == nil ? 0.8 : 1)
    }

    private var decisionSuffix: String {
        switch decision {
        case .confirm: return " · confirmed"
        case .drop: return " · day dropped"
        case .replace: return " · " + CanonicalBusinessEngine.bookingReplaceChosenText
        case nil: return ""
        }
    }

    private var replaceEnabled: Bool {
        OfflinePolicy.isEnabled(.replaceBooking, isOnline: isOnline)
    }

    /// RULEBOOK 1.41.0 §5: the third choice on an orange row, "Replace".
    private var replaceButton: some View {
        let selected = decision == .replace
        let color = ProjectWorksRevampColors.clashOrange
        return Button { onDecide(.replace) } label: {
            Text(CanonicalBusinessEngine.bookingReplaceLabel)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(selected ? Color.white : color)
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(Capsule().fill(selected ? color : ProjectWorksRevampColors.surface))
                .overlay(Capsule().stroke(color, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .disabled(!replaceEnabled)
        .opacity(replaceEnabled ? 1 : 0.45)
        .accessibilityLabel("\(CanonicalBusinessEngine.bookingReplaceHelp): \(row.dayLabel) for \(row.personName)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("bookingConflict.\(row.id).replace")
    }

    private func decisionButton(
        symbol: String,
        color: Color,
        selected: Bool,
        label: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(selected ? Color.white : color)
                .frame(width: 32, height: 32)
                .background(Circle().fill(selected ? color : ProjectWorksRevampColors.surface))
                .overlay(Circle().stroke(color, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// The conflict list as a confirm step for flows that save from one button (quick add, edit, Daily Overview,
/// Book Labour, My Schedule, manager site bookings). "Book" is enabled once every row is ticked or dropped; the
/// gate's completion gets the dropped `personKey|dayKey` pairs.
@MainActor
final class BookingConflictGate: ObservableObject {
    struct Pending: Identifiable {
        let id = UUID()
        let rows: [BookingConflictItem]
        let onConfirm: (BookingConflictChoices) -> Void
    }

    @Published var pending: Pending?
    /// Feedback only (review of #239): true while a save that already played `warningShown` (Book labour's unpaid
    /// break prompt) runs, so its conflict list does not play a second warning haptic. Changes nothing else.
    var skipsWarningHaptic = false

    /// Saves at once when there is nothing to decide; otherwise asks first. `afterDismiss`: the flow's own sheet is
    /// closing, so the list opens a moment later (one sheet at a time). Flows that do not save a Replace use this one:
    /// their rows are shown without it.
    func run(
        rows: [BookingConflictItem],
        afterDismiss: Bool = false,
        onConfirm: @escaping (Set<String>) -> Void
    ) {
        let plain = rows.map { row -> BookingConflictItem in
            var row = row
            row.replace = nil
            return row
        }
        runChoices(rows: plain, afterDismiss: afterDismiss) { onConfirm($0.dropped) }
    }

    /// RULEBOOK 1.41.0 §5: as `run`, with Replace on the rows that offer it; the completion gets every choice.
    func runChoices(
        rows: [BookingConflictItem],
        afterDismiss: Bool = false,
        onConfirm: @escaping (BookingConflictChoices) -> Void
    ) {
        if rows.isEmpty {
            onConfirm(BookingConflictChoices())
            return
        }
        let next = Pending(rows: rows, onConfirm: onConfirm)
        let playsWarning = !skipsWarningHaptic
        if afterDismiss {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard let self else { return }
                self.pending = next
                // Feedback guide §4 `warningShown`: the double-booking and leave list stops this save (haptic only).
                if playsWarning { Feedback.play(.warningShown) }
            }
        } else {
            pending = next
            if playsWarning { Feedback.play(.warningShown) }
        }
    }

    /// One booking (one person, one day): saves when nothing clashes or the row is ticked; dropping the day saves
    /// nothing.
    func runSingle(rows: [BookingConflictItem], afterDismiss: Bool = false, save: @escaping () -> Void) {
        run(rows: rows, afterDismiss: afterDismiss) { dropped in
            guard dropped.isEmpty else { return }
            save()
        }
    }

    /// RULEBOOK 1.41.0: `runSingle` with Replace — `save` gets the bookings to replace (empty for ✓).
    func runSingleReplacing(
        rows: [BookingConflictItem],
        afterDismiss: Bool = false,
        save: @escaping ([RulebookBookingReplaceRef]) -> Void
    ) {
        runChoices(rows: rows, afterDismiss: afterDismiss) { choices in
            guard choices.dropped.isEmpty else { return }
            save(choices.allReplaced)
        }
    }
}

struct BookingConflictSheet: View {
    let pending: BookingConflictGate.Pending
    let onDone: () -> Void
    @State private var decisions: [String: BookingConflictDecision] = [:]

    private var resolved: Bool { BookingConflictResolution.resolved(pending.rows, decisions: decisions) }

    var body: some View {
        NavigationStack {
            ScrollView {
                BookingConflictRowsView(rows: pending.rows, decisions: $decisions)
                    .padding(16)
            }
            .background(ProjectWorksRevampColors.canvas.ignoresSafeArea())
            .navigationTitle("Check these days")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onDone() }
                        .accessibilityIdentifier("bookingConflictSheet.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Book") {
                        let choices = BookingConflictResolution.choices(pending.rows, decisions: decisions)
                        let confirm = pending.onConfirm
                        onDone()
                        confirm(choices)
                    }
                    .disabled(!resolved)
                    .accessibilityIdentifier("bookingConflictSheet.book")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

extension View {
    /// Presents the gate's conflict list when a flow asks for it.
    func bookingConflictSheet(_ gate: BookingConflictGate) -> some View {
        modifier(BookingConflictSheetModifier(gate: gate))
    }
}

private struct BookingConflictSheetModifier: ViewModifier {
    @ObservedObject var gate: BookingConflictGate

    func body(content: Content) -> some View {
        content.sheet(item: $gate.pending) { pending in
            BookingConflictSheet(pending: pending) { gate.pending = nil }
        }
    }
}

/// `bookingLeaveConflicts` for a booking about to be saved, as purple rows (RULEBOOK 1.16.0). Inputs only.
enum BookingLeaveConflictItems {
    struct Booked {
        var person: BookingLeaveConflictInputs.Person
        var name: String
    }

    /// The person behind a week-grid row or picker: books under the first operative id (stored), else the first
    /// users id; every other id is one leave may be stored under.
    static func person(operativeIds: [UUID], userIds: [String], email: String? = nil) -> BookingLeaveConflictInputs.Person {
        let storedOperativeIds = operativeIds.map { Booking.operativeMatchKey(for: $0) }
        let id = storedOperativeIds.first ?? userIds.first ?? ""
        return BookingLeaveConflictInputs.Person(
            id: id,
            userId: userIds.first,
            operativeIds: Array(storedOperativeIds.dropFirst()) + userIds.dropFirst(),
            email: email
        )
    }

    /// RULEBOOK 1.104.0 §5 `bookingLeaveConflicts` (`personEmailSet`): leave whose `userId` / `operativeId` is the
    /// person's email (older iOS builds stored it) is matched only when the person's email reaches the rule — the
    /// roster carries users documents' emails, but an Operatives row with no account is not on it. The email of the
    /// first Operatives row or users document under these ids (stored ids, matched without case). Inputs only.
    static func email(operativeIds: [UUID], userIds: [String], operatives: [Operative], users: [AppUser]) -> String? {
        let rowIds = Set(operativeIds.map { Booking.operativeMatchKey(for: $0).lowercased() })
        let accountIds = Set(userIds.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let fromRow = operatives.first { operativeIds.contains($0.id) || rowIds.contains($0.documentId.lowercased()) }?.email
        let fromAccount = users.first { accountIds.contains($0.id.lowercased()) }?.email
        for candidate in [fromRow, fromAccount] {
            let trimmed = (candidate ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    static func items(
        booked: [Booked],
        dates: [Date],
        holidays: [HolidayBooking],
        users: [AppUser],
        policy: OrgPayrollTimePolicy,
        timeSlot: String?,
        workStartTime: String? = nil,
        workEndTime: String? = nil
    ) -> [BookingConflictItem] {
        let people = booked.map(\.person).filter { !$0.id.isEmpty }
        let conflicts = BookingLeaveConflictInputs.conflicts(
            people: people,
            dates: dates,
            holidays: holidays,
            users: users,
            policy: policy,
            timeSlot: timeSlot,
            workStartTime: workStartTime,
            workEndTime: workEndTime
        )
        return conflicts.map { row in
            let name = booked.first { $0.person.id == row.personId }?.name ?? "This person"
            return BookingConflictItem.leave(row, personName: name)
        }
    }
}

/// The conflict rows inline in a one-day form (quick add, edit booking): shown under the heading, and the form saves
/// only once each is ticked or dropped. Dropping the day saves nothing.
struct InlineBookingConflicts: View {
    let rows: [BookingConflictItem]
    @Binding var decisions: [String: BookingConflictDecision]

    var body: some View {
        BookingConflictRowsView(rows: rows, decisions: $decisions)
    }
}

extension BookingLeaveConflictItems {
    /// Leave rows for one operative booking as it will be saved (edit booking, Daily Overview change booking).
    static func items(
        for booking: Booking,
        personName: String,
        holidays: [HolidayBooking],
        operatives: [Operative],
        users: [AppUser],
        policy: OrgPayrollTimePolicy
    ) -> [BookingConflictItem] {
        items(
            booked: [Booked(
                person: BookingLeaveConflictInputs.person(operativeId: booking.operativeId, operatives: operatives, users: users),
                name: personName
            )],
            dates: [booking.date],
            holidays: holidays,
            users: users,
            policy: policy,
            timeSlot: booking.timeSlot.rawValue,
            workStartTime: booking.workStartTime,
            workEndTime: booking.workEndTime
        )
    }

    /// Leave rows for one manager site booking as it will be saved (My Schedule, manager bookings).
    static func items(
        for booking: ManagerSiteBooking,
        personName: String,
        holidays: [HolidayBooking],
        operatives: [Operative],
        users: [AppUser],
        policy: OrgPayrollTimePolicy
    ) -> [BookingConflictItem] {
        let person = users.first { $0.id == booking.userId }
            .map { BookingLeaveConflictInputs.person(user: $0, operatives: operatives, users: users) }
            ?? BookingLeaveConflictInputs.withLeaveCheckPerson(
                BookingLeaveConflictInputs.Person(id: booking.userId, userId: booking.userId),
                operatives: operatives, users: users
            )
        return items(
            booked: [Booked(person: person, name: personName)],
            dates: [booking.date],
            holidays: holidays,
            users: users,
            policy: policy,
            timeSlot: booking.timeSlot.rawValue,
            workStartTime: booking.workStartTime,
            workEndTime: booking.workEndTime
        )
    }
}
