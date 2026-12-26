import Foundation

/// RULEBOOK 1.190.0 §4.5 (`paymentRunSettingsAfterModeChange`, its `draft`): what was typed for the second payment run's
/// reminder stays while the page shows a recurring timeframe, which has one, so switching the type and back before saving
/// loses nothing. What is shown and saved is still `parseTimesheetSubmissionList` of the type chosen.
struct KeptSecondReminder: Equatable {
    private(set) var row: CanonicalBusinessEngine.CanonicalTimesheetSubmissionEntry?

    /// Called once the type of `draft` has changed, before its reminders are rebuilt for the new type.
    mutating func modeChanged(_ draft: inout OrganizationInvoicingSettings) {
        let rows = draft.timesheetSubmission ?? []
        if draft.paymentRunMode == .recurringTimeframe {
            row = rows.count >= 2 ? rows[1] : nil
        } else if rows.count == 1, let row {
            draft.timesheetSubmission = rows + [row]
        }
    }
}
