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
