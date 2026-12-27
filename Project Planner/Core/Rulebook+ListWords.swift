//
//  Rulebook+ListWords.swift
//  Project Planner
//
//  RULEBOOK 1.187.0 and 1.185.0: sentences the iPhone had written out itself, now the rulebook's (the same words), and
//  whether a file may be reported.
//

import Foundation

extension CanonicalBusinessEngine {
    /// `TIMESHEET_UTR_BLANK_MESSAGE`: before a timesheet is made without a UTR number.
    nonisolated static let timesheetUTRBlankMessage: String =
        constant("TIMESHEET_UTR_BLANK_MESSAGE", as: String.self)
        ?? "Your UTR number is currently blank. Please fill this in via My Profile in Settings to ensure prompt payment."

    /// `orgComplianceShareLinksHeading(active)`: "Active share links · 2".
    nonisolated static func orgComplianceShareLinksHeading(_ active: Int) -> String {
        callJSON("orgComplianceShareLinksHeading", arguments: [active]) as? String ?? "Active share links · \(active)"
    }

    /// `variationLabourTwinWarning(trade, hoursEach)`: the same trade twice on a variation, its first part in bold.
    nonisolated static func variationLabourTwinWarning(trade: String, hoursEach: Double) -> (bold: String, rest: String) {
        let words = callJSON("variationLabourTwinWarning", arguments: [trade, hoursEach]) as? [String: Any]
        return (words?["bold"] as? String ?? "\(trade) is already on this variation", words?["rest"] as? String ?? "")
    }

    /// `fileReportAllowed` for a variation's evidence: not the viewer's own upload, nor a file that is still uploading.
    nonisolated static func evidenceReportAllowed(viewerUserId: String?, uploadedByUserId: String?, uploading: Bool) -> Bool {
        let input: [String: Any] = [
            "surface": "variation_evidence", "viewerUserId": viewerUserId ?? "",
            "uploadedByUserId": uploadedByUserId ?? "", "uploading": uploading,
        ]
        return callJSON("fileReportAllowed", arguments: [input]) as? Bool == true
    }
}

// MARK: - RULEBOOK 1.185.0

extension CanonicalBusinessEngine {
    /// `companyMapDefaultText(country)`: "Map default: London, UK", under Country when the country has no postcode box.
    nonisolated static func companyMapDefaultText(_ countryCode: String) -> String {
        callJSON("companyMapDefaultText", arguments: [countryCode]) as? String ?? ""
    }

    /// The blocking "Update required" screen. It must show even when the script does not run, so the words stay here too.
    nonisolated static let appUpdateRequiredTitle: String =
        constant("APP_UPDATE_REQUIRED_TITLE", as: String.self) ?? "Update required"
    nonisolated static let appUpdateRequiredMessage: String =
        constant("APP_UPDATE_REQUIRED_MESSAGE", as: String.self)
        ?? "This version of Project Planner is no longer supported. Update the app to keep using it."

    /// `APP_CHECK_HEADER`: the header the App Check token goes in.
    nonisolated static let appCheckHeader: String =
        constant("APP_CHECK_HEADER", as: String.self) ?? "X-Firebase-AppCheck"
}

// MARK: - RULEBOOK 1.201.0

/// A box of the variation form that holds a line not added yet, as `variationOpenLineMessage` takes it.
nonisolated struct VariationOpenLine {
    let kind: String
    let name: String
    /// Something but the name was typed (a cost, a quantity, a description).
    var typed = false
    var hours: Double = 0
    /// A line that is on the variation already is being changed.
    var editing = false
}

extension CanonicalBusinessEngine {
    /// `variationOpenLineMessage(lines)`: what Save says, and it saves nothing, while a line was typed but not added.
    nonisolated static func variationOpenLineMessage(_ lines: [VariationOpenLine]) -> String? {
        guard !lines.isEmpty else { return nil }
        let rows = lines.map { line -> [String: Any] in
            ["kind": line.kind, "name": line.name, "typed": line.typed, "hours": line.hours.isFinite ? line.hours : 0, "editing": line.editing]
        }
        return callJSON("variationOpenLineMessage", arguments: [rows]) as? String
    }

    /// Under the person's own signed-off timesheet.
    nonisolated static let timesheetSignedOffPersonNote: String =
        constant("TIMESHEET_SIGNED_OFF_PERSON_NOTE", as: String.self)
        ?? "To change this timesheet, ask your line manager. Agreed changes appear on a new timesheet."

    /// `timesheetEntryStartDayKey`: today where the timesheet covers it, else its last day (its first before it begins).
    nonisolated static func timesheetEntryStartDay(start: Date, end: Date, today: Date = Date()) -> Date {
        let input = ["todayKey": dayKey(for: today), "startDayKey": dayKey(for: start), "endDayKey": dayKey(for: end)]
        guard let key = callJSON("timesheetEntryStartDayKey", arguments: [input]) as? String, key != input["todayKey"] else { return today }
        return OrganizationRulebookContext.date(fromDayKey: key) ?? today
    }
}
