//
//  TimesheetExportReadySheet.swift
//  Project Planner
//
//  Which stored sheets Export may mark exported, and with which signed copy (docs/RULEBOOK.md §8, 1.176.0; web
//  `exportReadySheet` and `stampTimesheetExport`). Every answer is the rulebook's.
//

import Foundation

/// One person's stored sheet as Export may mark it exported, with its signed copy brought up to date, or why it is left
/// out. Asked when the export is prepared, and again of the sheet Export is about to mark, so what somebody added,
/// changed or removed meanwhile is in the signed copy, on the PDF and in the email.
@MainActor
enum TimesheetExportReadySheet {
    case ready(TimesheetDraft)
    case exported
    case unsigned
    /// Its bookings, or its pay, changed since it was signed.
    case changed
    /// Late extras wait for the line manager.
    case lateExtras
    /// Nothing more is exported; the text says why.
    case stopped(String)

    static func of(
        _ stored: TimesheetDraft,
        person: AppUser,
        week: WeekRange,
        viewer: AppUser,
        inputs: SignedTimesheetChanges.Inputs,
        history: OperativeDayRateHistoryCollection,
        payLoaded: Bool
    ) -> TimesheetExportReadySheet {
        var draft = stored
        if draft.exportedAt != nil { return .exported }
        guard draft.operativeSignedAt != nil else { return .unsigned }
        let policy = inputs.organization?.settings.payrollTimePolicy ?? .default
        let scheduleOptions = inputs.organization?.settings.myScheduleOptions ?? MyScheduleOptions()
        // RULEBOOK 1.47.0 §8 `signedTimesheetActions(change).mayExport`, re-checked on the fresh copy before
        // `exportedAt` is stamped: a reopened sheet is never exported on its stale snapshot.
        // RULEBOOK 1.102.0 §8 (web `prepareExport` → `periodBookingChanges({ payLoaded })`): Export compares pay
        // itself. The pay inputs have loaded by here — the rate history (`payLoaded`), the organisation working hours
        // and this person's pay overlay (`PrivatePayOverlayReadiness`, checked by the caller) — so the collector's
        // priced lines are passed with `payLoaded: true`, and a pay change after sign-off with no server marker yet
        // blocks the export.
        let pricedLines = TimesheetPayrollCollector.collect(
            for: person,
            week: week,
            bookings: inputs.bookings,
            managerBookings: inputs.managerBookings,
            operatives: inputs.operatives,
            projects: inputs.projects,
            smallWorks: inputs.smallWorks,
            history: history,
            policy: policy,
            organization: inputs.organization,
            scheduleOptions: scheduleOptions,
            relatedUsers: inputs.users
        ).lineItems
        // No answer (the script did not run) is not a clean sheet: stop rather than export unchecked.
        guard let change = SignedTimesheetChanges.change(
            draft: draft,
            user: person,
            period: week,
            inputs: inputs,
            lines: pricedLines,
            payLoaded: payLoaded
        ) else {
            return .stopped(TimesheetDraftStore.exportStoppedMessage)
        }
        if !CanonicalBusinessEngine.signedTimesheetActions(change).mayExport {
            // RULEBOOK 1.54.0 §8: a sheet held only by late extras is named with its own reason.
            return change.lateExtrasOnly ? .lateExtras : .changed
        }
        // RULEBOOK 1.46.0: a snapshot the rulebook could not check is never exported (fail closed).
        if let refusal = TimesheetWeeklyReportOverrideBuilder.applyIfFullyApproved(
            to: &draft,
            user: person,
            week: week,
            bookings: inputs.bookings,
            managerBookings: inputs.managerBookings,
            operatives: inputs.operatives,
            projects: inputs.projects,
            smallWorks: inputs.smallWorks,
            history: history,
            policy: policy,
            organization: inputs.organization,
            scheduleOptions: scheduleOptions,
            viewer: viewer,
            relatedUsers: inputs.users,
            snapshotInputsReady: true
        ) {
            return .stopped(refusal)
        }
        return .ready(draft)
    }
}

/// What Export's transaction does with the stored sheet it has just read.
nonisolated enum TimesheetExportStampStep {
    /// Nothing is written: `timesheetExportStampDecision`'s own answer.
    case answer(String)
    /// The signed copy was not made from this sheet (or there is none yet): it is made from this one first.
    case makeCopy
    case stamp([String: Any])

    /// `made` is the signed copy and the stored sheet it was made from. A copy goes onto that very sheet only. Nil when the
    /// script did not answer.
    static func next(
        stored: [String: Any],
        nextVersionExists: Bool,
        made: (stored: RulebookJSONBox, signedCopy: RulebookJSONBox)?,
        sheetDocId: String
    ) -> TimesheetExportStampStep? {
        let signedCopy: [String: Any]? = made.flatMap {
            (stored as NSDictionary).isEqual($0.stored.object as NSDictionary) ? $0.signedCopy.object : nil
        }
        let copyNow: [String: Any] = signedCopy ?? (stored["weeklyReportOverride"] as? [String: Any]) ?? [:]
        // RULEBOOK 1.142.0 §8: the rulebook decides. A late extra the person deleted while the export was being prepared
        // is no longer on the sheet: it is sent back to the line manager, never paid.
        guard let decision = CanonicalBusinessEngine.timesheetExportStampDecision(
            stored: FirebaseBackend.firestoreJSON(stored) as? [String: Any] ?? [:],
            nextVersionExists: nextVersionExists,
            weeklyReportOverride: FirebaseBackend.firestoreJSON(copyNow),
            sheetDocId: sheetDocId
        ) else { return nil }
        if decision == "already-exported" || decision == "superseded" { return .answer(decision) }
        guard let signedCopy else { return .makeCopy }
        return decision == "stamped" ? .stamp(signedCopy) : .answer(decision)
    }
}
