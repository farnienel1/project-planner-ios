//
//  Rulebook+Group3Alignment.swift
//  Project Planner
//
//  RULEBOOK 1.134.0 (web / iPhone alignment group 3, owner decisions 20 Dec, `docs/WEB_IOS_ALIGNMENT.md` rows 10–15).
//  Typed wrappers for web `lib/canonical/timesheetExportDelivery.ts`, the 1.134.0 additions to `claimEvidence.ts`,
//  `payeClaims.ts` and `notificationRecipients.ts`, called through `CanonicalBusinessEngine.callJSON` / `constant`.
//  Swift builds the inputs and reads the answers; nothing is decided here. The fallbacks are the rulebook's own words,
//  used only when the packed script did not answer.
//

import Foundation

/// One export email (`timesheetExportEmailBatches`): a pay run and the positions of its sheets in the input.
nonisolated struct TimesheetExportEmailBatch: Equatable, Sendable {
    let startDayKey: String
    let endDayKey: String
    /// `paymentRunPeriodText` of the run: the email's title line.
    let periodText: String
    let indexes: [Int]
}

/// What one pay run's export email carries (RULEBOOK 1.142.0 §8 `timesheetExportEmailData`).
nonisolated struct TimesheetExportEmailContent: Sendable {
    /// `attach`; over the size limit `linksOnly` when every PDF has a backup link, else `tooLarge` (nothing is sent).
    nonisolated enum Delivery: String, Sendable {
        case attach
        case linksOnly
        case tooLarge
    }

    let weekTitle: String
    let paymentRunStamp: String
    /// How many PDFs were built, never how many sheets the run has.
    let timesheetCount: Int
    let downloadLinks: [(fileName: String, url: String)]
    let delivery: Delivery
}

/// How one pay run's export email went (`timesheetExportSummaryMessage` `emailRuns`). `count`: the PDFs it was about.
nonisolated struct TimesheetExportEmailRun: Equatable, Sendable {
    let run: String
    let sent: Bool
    let count: Int
    var reason: String? = nil
}

/// One JPEG encoding to try for a claim evidence photo (`claimEvidencePhotoEncodeAttempts`).
nonisolated struct ClaimEvidencePhotoEncodeAttempt: Equatable, Sendable {
    let longEdge: Int
    let quality: Double
}

extension CanonicalBusinessEngine {
    // MARK: Row 15 — pay-run dates in notices and emails

    /// `paymentRunPeriodText(startDayKey, endDayKey)`: "1 – 15 December 2026" from organisation-zone day keys. Nil when
    /// the script did not answer or a key is not "YYYY-MM-DD".
    nonisolated static func paymentRunPeriodText(startDayKey: String, endDayKey: String) -> String? {
        guard let text = callJSON("paymentRunPeriodText", arguments: [startDayKey, endDayKey]) as? String,
              !text.isEmpty else { return nil }
        return text
    }

    /// `paymentRunPeriodText` of a pay run's first and last instants, each read as its day in the organisation zone
    /// (`OrganizationWeekSupport.dayKey`, never the phone's zone or locale). Nil when the script did not answer.
    nonisolated static func paymentRunPeriodText(start: Date, end: Date) -> String? {
        paymentRunPeriodText(
            startDayKey: OrganizationWeekSupport.dayKey(start),
            endDayKey: OrganizationWeekSupport.dayKey(end)
        )
    }

    // MARK: Row 10 — one export email per pay run

    /// `timesheetExportEmailBatches(sheets)`: the sheets grouped by pay run, oldest first. Nil when the script did not
    /// answer.
    nonisolated static func timesheetExportEmailBatches(
        _ sheets: [(startDayKey: String, endDayKey: String)]
    ) -> [TimesheetExportEmailBatch]? {
        let input: [[String: Any]] = sheets.map { ["startDayKey": $0.startDayKey, "endDayKey": $0.endDayKey] }
        guard let rows = callJSON("timesheetExportEmailBatches", arguments: [input]) as? [[String: Any]] else { return nil }
        return rows.compactMap { row in
            guard let start = row["startDayKey"] as? String,
                  let end = row["endDayKey"] as? String,
                  let period = row["periodText"] as? String,
                  let indexes = row["indexes"] as? [Any] else { return nil }
            return TimesheetExportEmailBatch(
                startDayKey: start,
                endDayKey: end,
                periodText: period,
                indexes: indexes.compactMap { ($0 as? NSNumber)?.intValue }
            )
        }
    }

    /// RULEBOOK 1.142.0 §8 `timesheetExportEmailData({ run, files })`: the email of one pay run whose PDFs are `files`
    /// (`downloadUrl` when its backup uploaded). Nil when there are none, or the script did not answer.
    nonisolated static func timesheetExportEmailData(
        periodText: String,
        paymentRunStamp: String,
        files: [(fileName: String, downloadUrl: String?, byteLength: Int)]
    ) -> TimesheetExportEmailContent? {
        let run: [String: Any] = ["periodText": periodText, "paymentRunStamp": paymentRunStamp]
        let fileRows: [[String: Any]] = files.map { file in
            ["fileName": file.fileName, "downloadUrl": RulebookJSON.orNull(file.downloadUrl), "byteLength": file.byteLength]
        }
        let input: [String: Any] = ["run": run, "files": fileRows]
        guard let answer = callJSON("timesheetExportEmailData", arguments: [input]) as? [String: Any],
              let weekTitle = answer["weekTitle"] as? String,
              let stamp = answer["paymentRunStamp"] as? String,
              let count = (answer["timesheetCount"] as? NSNumber)?.intValue,
              let links = answer["downloadLinks"] as? [[String: Any]],
              let delivery = (answer["delivery"] as? String).flatMap({ TimesheetExportEmailContent.Delivery(rawValue: $0) })
        else { return nil }
        var downloadLinks: [(fileName: String, url: String)] = []
        for link in links {
            guard let fileName = link["fileName"] as? String, let url = link["url"] as? String else { return nil }
            downloadLinks.append((fileName: fileName, url: url))
        }
        return TimesheetExportEmailContent(
            weekTitle: weekTitle,
            paymentRunStamp: stamp,
            timesheetCount: count,
            downloadLinks: downloadLinks,
            delivery: delivery
        )
    }

    /// RULEBOOK 1.190.0 §8 `timesheetExportEmailRetry({ status, retryAfter, sends, nowMs })`: whether an export email that was
    /// not sent is asked for once more, and after how many milliseconds. `status` nil = no answer; `sends` counts the send
    /// that failed. Nil when the script did not answer (it is not asked again).
    nonisolated static func timesheetExportEmailRetry(
        status: Int?, retryAfter: String?, sends: Int, nowMs: Double
    ) -> (askAgain: Bool, waitMs: Int)? {
        let input: [String: Any] = [
            "status": RulebookJSON.orNull(status), "retryAfter": RulebookJSON.orNull(retryAfter), "sends": sends, "nowMs": nowMs,
        ]
        guard let answer = callJSON("timesheetExportEmailRetry", arguments: [input]) as? [String: Any],
              let askAgain = answer["askAgain"] as? Bool, let waitMs = (answer["waitMs"] as? NSNumber)?.intValue else { return nil }
        return (askAgain: askAgain, waitMs: waitMs)
    }

    /// `TIMESHEET_EXPORT_TOO_LARGE_REASON`: why a run's email was not sent when its files are over the limit.
    nonisolated static var timesheetExportTooLargeReason: String {
        constant("TIMESHEET_EXPORT_TOO_LARGE_REASON", as: String.self)
            ?? "the timesheet PDFs are larger than the 10 MB email limit; download them from the backup links instead"
    }

    // MARK: Row 11 — Export waits while anyone's pay details load

    /// `TIMESHEET_EXPORT_PAY_LOADING_MESSAGE` ("Loading pay details…").
    nonisolated static var timesheetExportPayLoadingMessage: String {
        constant("TIMESHEET_EXPORT_PAY_LOADING_MESSAGE", as: String.self) ?? "Loading pay details…"
    }

    /// `timesheetExportPayWait(statuses)` with statuses `ready` / `loading` / `failed`: `wait` true while anyone is still
    /// loading (then nobody is exported). Nil when the script did not answer.
    nonisolated static func timesheetExportPayWait(_ statuses: [String]) -> (wait: Bool, message: String?)? {
        guard let answer = callJSON("timesheetExportPayWait", arguments: [statuses]) as? [String: Any],
              let wait = answer["wait"] as? Bool else { return nil }
        return (wait, answer["message"] as? String)
    }

    // MARK: Row 12 — claim evidence photos

    /// `CLAIM_EVIDENCE_PHOTO_SPEC.targetBytes` (about 2.5 MB).
    /// Nil when the script did not answer.
    nonisolated static var claimEvidencePhotoTargetBytes: Int? {
        guard let spec = constant("CLAIM_EVIDENCE_PHOTO_SPEC", as: [String: AnyDecodableNumber].self),
              let bytes = spec["targetBytes"]?.value else { return nil }
        return Int(bytes)
    }

    /// `claimEvidencePhotoStampText(atMs, timeZone)`: "21 Dec 2026, 14:05" in the organisation zone. Nil when the script
    /// did not answer.
    nonisolated static func claimEvidencePhotoStampText(
        at date: Date,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> String? {
        let ms = (date.timeIntervalSince1970 * 1000).rounded()
        guard let text = callJSON("claimEvidencePhotoStampText", arguments: [ms, timeZone]) as? String,
              !text.isEmpty else { return nil }
        return text
    }

    /// `claimEvidencePhotoEncodeAttempts(width, height)`: the encodings to try, in order. Nil when the script did not
    /// answer.
    nonisolated static func claimEvidencePhotoEncodeAttempts(width: Int, height: Int) -> [ClaimEvidencePhotoEncodeAttempt]? {
        guard let rows = callJSON("claimEvidencePhotoEncodeAttempts", arguments: [width, height]) as? [[String: Any]] else {
            return nil
        }
        let attempts: [ClaimEvidencePhotoEncodeAttempt] = rows.compactMap { row in
            guard let edge = (row["longEdge"] as? NSNumber)?.intValue,
                  let quality = (row["quality"] as? NSNumber)?.doubleValue else { return nil }
            return ClaimEvidencePhotoEncodeAttempt(longEdge: edge, quality: quality)
        }
        return attempts.isEmpty ? nil : attempts
    }

    /// `claimEvidencePhotoStampScale(longEdge)`: the stamp's scale (1 at or below 1280 px). 1 when the script did not
    /// answer.
    nonisolated static func claimEvidencePhotoStampScale(longEdge: Int) -> Double {
        (callJSON("claimEvidencePhotoStampScale", arguments: [longEdge]) as? NSNumber)?.doubleValue ?? 1
    }

    // MARK: Row 13 — a claim report saved without its PDF

    /// `PAYE_CLAIM_REPORT_PDF_FAILED_MESSAGE`.
    nonisolated static var payeClaimReportPDFFailedMessage: String {
        constant("PAYE_CLAIM_REPORT_PDF_FAILED_MESSAGE", as: String.self)
            ?? "The report was saved but the PDF could not be made."
    }

    // MARK: Row 14 — a person's name in a notice

    /// `NOTICE_PERSON_UNKNOWN_NAME` ("Someone").
    nonisolated static var noticePersonUnknownName: String {
        constant("NOTICE_PERSON_UNKNOWN_NAME", as: String.self) ?? "Someone"
    }

    /// `noticePersonName(person)`: first name and surname, else the email, "Someone" only with neither.
    nonisolated static func noticePersonName(firstName: String, surname: String, email: String) -> String {
        let person: [String: Any] = ["firstName": firstName, "surname": surname, "email": email]
        if let name = callJSON("noticePersonName", arguments: [person]) as? String, !name.isEmpty { return name }
        // No answer from the script: the pre-1.134.0 iPhone wording (`AppUser.fullName`, which already reads the email
        // when there is no name), never a new rule.
        if firstName.isEmpty && surname.isEmpty { return email.isEmpty ? noticePersonUnknownName : email }
        return "\(firstName) \(surname)".trimmingCharacters(in: .whitespaces)
    }
}

/// A JSON number read from a constant map whose other values may not be numbers (`CLAIM_EVIDENCE_PHOTO_SPEC` holds a
/// list too).
nonisolated struct AnyDecodableNumber: Decodable, Sendable {
    let value: Double?

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        value = try? container.decode(Double.self)
    }
}

extension AppUser {
    /// RULEBOOK 1.134.0 §13 (row 14) `noticePersonName`: the name a notice gives this person.
    var noticeName: String {
        CanonicalBusinessEngine.noticePersonName(firstName: firstName, surname: surname, email: email)
    }
}
