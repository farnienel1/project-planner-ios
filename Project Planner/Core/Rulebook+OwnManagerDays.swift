//
//  Rulebook+OwnManagerDays.swift
//  Project Planner
//
//  RULEBOOK 1.183.0 §8 (fault 94): the days booked while somebody was a manager, on the timesheet they sign themselves
//  at operative level. Which of them are on the sheet is `ownTimesheetManagerBookings`; this file hands the script what
//  the page holds (web `lib/timesheets/ownManagerDays.ts`). Nothing here is asked for a person without such days, nor for
//  anybody who reads every booking: a line manager's page, sign-off, export and the Weekly report never use it.
//

import Foundation

extension CanonicalBusinessEngine {
    /// `ownTimesheetManagerBookings({ personId, sheet, change, otherSheets, managerSiteBookings })`: the stored ids of the
    /// manager site bookings on the sheet. `otherSheets` nil = the person's other timesheets could not be read. Nil when
    /// the script did not answer.
    nonisolated static func ownTimesheetManagerBookingIds(
        personId: String,
        sheet: [String: Any]?,
        waitingFor: String?,
        otherSheets: [[String: Any]]?,
        managerSiteBookings: [[String: Any]]
    ) -> [String]? {
        let input: [String: Any] = [
            "personId": personId,
            "sheet": sheet ?? NSNull(),
            "change": ["waitingFor": waitingFor ?? NSNull()] as [String: Any],
            "otherSheets": otherSheets ?? NSNull(),
            "managerSiteBookings": managerSiteBookings,
        ]
        guard let rows = callJSON("ownTimesheetManagerBookings", arguments: [input]) as? [[String: Any]] else { return nil }
        return rows.compactMap { $0["id"] as? String }
    }
}

/// The person's stored timesheets as they were read for `ownTimesheetManagerBookings`.
@MainActor
final class OwnStoredTimesheets {
    /// What they were read for (`OwnManagerDays.readKey`).
    let key: String
    /// Nil when they could not be read.
    private let documents: [StoredReportDocument]?
    /// The last answer of `others`: the page asks many times while it draws.
    private var last: (openSheetId: String, keys: [UUID: String], sheets: [[String: Any]])?

    init(key: String, documents: [StoredReportDocument]?) {
        self.key = key
        self.documents = documents.map { $0.filter { $0.id.hasPrefix("timesheet_") } }
    }

    var couldNotBeRead: Bool { documents == nil }

    /// Every one except the open sheet and its other versions (`parseTimesheetRevisionDocId`). `openSheetId`: the first
    /// version of the open sheet, "" when nothing is stored for it. Nil when they could not be read.
    func others(than openSheetId: String, keys: [UUID: String]) -> [[String: Any]]? {
        guard let documents else { return nil }
        if let last, last.openSheetId == openSheetId, last.keys == keys { return last.sheets }
        let sheets = documents
            .filter { (CanonicalBusinessEngine.parseTimesheetRevisionDocId($0.id)?.baseDocumentId ?? $0.id) != openSheetId }
            .map { SignedTimesheetChangeInputs.otherStoredSheet($0.data, keys: keys) }
        last = (openSheetId, keys, sheets)
        return sheets
    }
}

/// The manager site bookings on the person's own timesheet page (web `TimesheetPeriodPage`, `mode === 'mine'`).
@MainActor
enum OwnManagerDays {
    /// Whether the rule can decide a sheet of the signed-in person at all: they do not read every booking
    /// (`readsEveryBooking`) and there is a manager site booking. While their profile is not known: no, so the lines are the
    /// ones the page always had. Asked first: for everybody else nothing more is worked out.
    static func mayApply(to managerSiteBookings: [ManagerSiteBooking]) -> Bool {
        guard !managerSiteBookings.isEmpty, let viewer = JobAccessContext.readViewer else { return false }
        return !CanonicalBusinessEngine.readsEveryBooking(viewer)
    }

    /// Whether it decides this one: the pay run's lines, from every booking, hold a manager site booking (web
    /// `ownManagerDays`).
    static func ruleDecides(lines: [TimesheetPayrollLineItem]) -> Bool {
        lines.contains { $0.id.hasPrefix("mgr-") }
    }

    static func readKey(organizationId: String, personId: String, attempt: Int) -> String {
        "\(organizationId)|\(personId)|\(attempt)"
    }

    /// The first version of the sheet on the page (`baseDocumentId`): the version it was read from, else the original of
    /// this pay run.
    static func openSheetId(draft: TimesheetDraft, sheetUserId: String, weekStart: Date) -> String {
        TimesheetDraftStore.latestVersionChain(for: draft, userId: sheetUserId, weekStart: weekStart).last?.baseDocumentId ?? ""
    }

    /// The manager site bookings on the sheet, or nil when the script did not answer.
    /// `waitingFor`: the change since the signature, worked out from every booking (`signedTimesheetBookingChanges`).
    /// `otherSheets` nil: not read yet, or they could not be read.
    static func bookings(
        personId: String,
        draft: TimesheetDraft,
        waitingFor: String?,
        otherSheets: [[String: Any]]?,
        keys: [UUID: String],
        from managerSiteBookings: [ManagerSiteBooking]
    ) -> [ManagerSiteBooking]? {
        let rows: [[String: Any]] = managerSiteBookings.map {
            ["id": $0.documentKey, "userId": $0.userId, "restoredFrom": $0.restoredFrom ?? NSNull()]
        }
        guard let ids = CanonicalBusinessEngine.ownTimesheetManagerBookingIds(
            personId: personId,
            sheet: SignedTimesheetChangeInputs.sheet(draft, keys: keys),
            waitingFor: waitingFor,
            otherSheets: otherSheets,
            managerSiteBookings: rows
        ) else { return nil }
        let onSheet = Set(ids)
        return managerSiteBookings.filter { onSheet.contains($0.documentKey) }
    }
}
