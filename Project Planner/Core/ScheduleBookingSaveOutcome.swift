//
//  ScheduleBookingSaveOutcome.swift
//  Project Planner
//
//  1.33.1: what the project / small works "Schedule booking" screen does once Confirm has saved. Screen flow only —
//  which bookings are written, and how, is unchanged (`BookingStore`). Before 1.33.1 the screen judged an edit by the
//  store's last `errorMessage` (which an earlier load could have left) and, when nothing counted as saved, cleared every
//  choice and stayed open with nothing said.
//

import Foundation

enum ScheduleBookingSaveOutcome: Equatable {
    /// Every booking confirmed by the server: the "Booking Confirmed" sheet, then the screen closes.
    case confirmed
    /// Every booking kept, at least one queued as Pending sync (the server did not confirm in time, or offline).
    case pendingSync(String)
    /// Some bookings kept (saved or queued), some refused: the message says why.
    case savedWithProblem(String)
    /// Nothing saved and the store said why (for example a refusal): the screen stays with the choices kept.
    case notSaved(String)
    /// Nothing new to save (every booking was already there with these hours).
    case nothingToSave

    static let nothingToSaveMessage = "Nothing new to save. These people are already booked at these times."
    /// Every conflict row was ✕-dropped, so nothing is booked (RULEBOOK 1.16.0 §5: "dropping every day saves nothing").
    static let allDroppedMessage = "Nothing booked. Every clashing day was dropped."

    /// RULEBOOK 1.16.0 §5 (web `conflictsResolved`): the double-booking review's Confirm is on once every clashing
    /// person is ticked (book anyway) or ✕ (dropped) — whether or not anyone is left to book. Before 1.33.1 a ✕ on the
    /// only person emptied the selection and Confirm stayed grey; a ✓ enabled it.
    static func clashReviewConfirmEnabled(
        selectedCount: Int,
        droppedCount: Int,
        awaitingDecisionCount: Int,
        hasDates: Bool,
        isBooking: Bool
    ) -> Bool {
        guard hasDates, !isBooking, awaitingDecisionCount == 0 else { return false }
        return selectedCount > 0 || droppedCount > 0
    }

    /// 1.33.1 review item 4: decided from each booking's own outcome (`BookingSaveResult`), never from a count made
    /// before the save ran. A queued booking counts as saved (Pending sync), never as "not saved".
    static func decide(results: [BookingSaveResult]) -> ScheduleBookingSaveOutcome {
        // A double tap's second call (`alreadySaving`) is not an outcome: the save already running reports it.
        let results = results.filter { $0 != .alreadySaving }
        guard !results.isEmpty else { return .nothingToSave }
        var refusal: String?
        var queued: String?
        var keptCount = 0
        for result in results {
            switch result {
            case .saved:
                keptCount += 1
            case .queued(let message):
                keptCount += 1
                if queued == nil { queued = message }
            case .refused(let message):
                if refusal == nil { refusal = message }
            case .alreadySaving:
                continue
            }
        }
        let refusalMessage = (refusal?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "This booking could not be saved."
        if keptCount == 0 { return .notSaved(refusalMessage) }
        if refusal != nil { return .savedWithProblem(refusalMessage) }
        if let queued {
            let text = queued.trimmingCharacters(in: .whitespacesAndNewlines)
            return .pendingSync(text.isEmpty ? BookingStore.pendingSyncMessage : text)
        }
        return .confirmed
    }

    /// Some were saved and some were not: why, then who or which days are saved, in the website's words
    /// (`partialSaveMessage`). While nobody knows whether a Replace went through, not that the rest were not saved.
    static func partlySavedMessage(_ message: String, saved: [String]) -> String {
        guard !saved.isEmpty else { return message }
        var stopped = message
        for (phrase, instead) in [("\\s*—\\s*nothing was saved\\.?", "."), ("\\s*Nothing was saved\\.?", "")] {
            stopped = stopped.replacingOccurrences(of: phrase, with: instead, options: [.regularExpression, .caseInsensitive])
        }
        stopped = stopped.trimmingCharacters(in: .whitespacesAndNewlines)
        if let last = stopped.last, !".!?".contains(last) { stopped += "." }
        let rest = message.contains(BookingReplaceMessages.notConfirmed) ? "" : " The rest were not saved."
        return "\(stopped) Already saved: \(saved.joined(separator: "; ")).\(rest)"
    }

    /// Whether the screen's choices are cleared (they are kept only when nothing saved, so the booker can try again).
    var clearsSelection: Bool {
        if case .notSaved = self { return false }
        return true
    }

    /// Whether OK on the alert closes the screen.
    var closesScreen: Bool {
        switch self {
        case .confirmed, .pendingSync, .savedWithProblem, .nothingToSave: return true
        case .notSaved: return false
        }
    }
}

struct ScheduleBookingSaveAlert: Identifiable, Equatable {
    let id = UUID()
    let outcome: ScheduleBookingSaveOutcome
    let message: String
    /// An Edit booking save from the Scheduling grid (one booking), rather than a Schedule booking Confirm.
    var isEdit: Bool = false

    static let editSavedMessage = "Booking saved."

    /// 1.33.1 review item 2: what the Scheduling grid's Edit booking shows once its sheet has closed — saved, Pending
    /// sync, or not saved with why — from this save's own outcome.
    /// Review NIT 5: nil for `alreadySaving` (a double tap): the save already running shows its own alert.
    static func forEdit(_ result: BookingSaveResult) -> ScheduleBookingSaveAlert? {
        if result == .alreadySaving { return nil }
        let outcome = ScheduleBookingSaveOutcome.decide(results: [result])
        switch outcome {
        case .confirmed, .nothingToSave:
            return ScheduleBookingSaveAlert(outcome: .confirmed, message: editSavedMessage, isEdit: true)
        case .pendingSync(let message), .savedWithProblem(let message), .notSaved(let message):
            return ScheduleBookingSaveAlert(outcome: outcome, message: message, isEdit: true)
        }
    }

    var title: String {
        if isEdit {
            switch outcome {
            case .confirmed, .nothingToSave: return "Booking saved"
            case .pendingSync: return "Booking saved — Pending sync"
            case .savedWithProblem, .notSaved: return "Booking not saved"
            }
        }
        switch outcome {
        case .confirmed: return "Booking confirmed"
        case .pendingSync: return "Booking saved — Pending sync"
        case .savedWithProblem: return "Some bookings not saved"
        case .notSaved: return "Booking not saved"
        case .nothingToSave: return "Nothing to save"
        }
    }
}
