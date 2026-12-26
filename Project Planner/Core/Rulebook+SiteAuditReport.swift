import Foundation

/// RULEBOOK 1.68.0 §29: the site audit report and field limits come from the packed script, never Swift.
/// `siteAuditReportLayout` lays the whole report out (wrapped lines, card heights, page breaks, "Page n of N",
/// photo boxes); `SiteAuditPDFBuilder` only draws its ops, so the iPhone PDF matches web's.
extension CanonicalBusinessEngine {
    /// `siteAuditListStats(audits).photoCount`: "Photos" above a list of audits, the items that have one (RULEBOOK 1.188.0
    /// §22, point 137). `items`: per audit, each item's photo address, "" when it has none. Nil: no answer.
    nonisolated static func siteAuditPhotoCount(_ items: [[String]]) -> Int? {
        let audits = items.map { photos in ["items": photos.map { ["imageURL": $0] }] }
        let options: [String: Any] = ["typeReading": "stored"]
        let stats = callJSON("siteAuditListStats", arguments: [audits, options]) as? [String: Any]
        return (stats?["photoCount"] as? NSNumber)?.intValue
    }

    /// `siteAuditReportLayout(input)` → `{ page, pages: [{ number, ops }], fileName, reference }`.
    nonisolated static func siteAuditReportLayout(_ input: [String: Any]) -> [String: Any]? {
        callJSON("siteAuditReportLayout", arguments: [input]) as? [String: Any]
    }

    /// `siteAuditReportInput({ audit, organizationName, job, photos, logo, timeZone })` (review of #262): the report's
    /// input composed the same way as web — the job's address lines (never map coordinates), a stored photo that did
    /// not load keeps a 4 : 3 box — so the same audit gives the same pages on both apps.
    nonisolated static func siteAuditReportInput(_ args: [String: Any]) -> [String: Any]? {
        callJSON("siteAuditReportInput", arguments: [args]) as? [String: Any]
    }

    /// `siteAuditPhotoAnswer({ status, drawable }) === 'never'` (RULEBOOK 1.187.0): the photo cannot load however often it
    /// is asked for (the file is missing, too large, or no picture). `status`: nil when no answer came. False, so the
    /// person is asked to try again, when the script did not answer.
    nonisolated static func siteAuditPhotoNeverLoads(status: Int?, drawable: Bool? = nil) -> Bool {
        var input: [String: Any] = ["status": status.map { $0 as Any } ?? NSNull()]
        if let drawable { input["drawable"] = drawable }
        return callJSON("siteAuditPhotoAnswer", arguments: [input]) as? String == "never"
    }

    /// `siteAuditPdfPhotosNotice({ photos, photosNotDrawn, photosUnreadable, device: 'phone' })` (RULEBOOK 1.187.0): what the
    /// share button says when some photos are grey boxes in the PDF. Nil when every photo is in it.
    nonisolated static func siteAuditPdfPhotosNotice(photos: Int, notDrawn: Int, neverLoad: Int) -> String? {
        let input: [String: Any] = [
            "photos": photos, "photosNotDrawn": notDrawn, "photosUnreadable": neverLoad, "device": "phone",
        ]
        return callJSON("siteAuditPdfPhotosNotice", arguments: [input]) as? String
    }

    /// `siteAuditReportTextLines(layout)`: each page's text, in drawing order (the shared fixture compares these).
    nonisolated static func siteAuditReportTextLines(_ layout: [String: Any]) -> [[String]]? {
        callJSON("siteAuditReportTextLines", arguments: [layout]) as? [[String]]
    }

    /// `siteAuditPhotoObjectPath({ kind, organizationId, userId, auditId, createdAtMs, index, extension })` (final
    /// review of #389 / #262): where one site audit photo is stored, `{uid}_{createdAtMs + index}.{ext}` — unique per
    /// item, the same on every retry of that queued copy.
    nonisolated static func siteAuditPhotoObjectPath(
        kind: String,
        organizationId: String,
        userId: String,
        auditId: String,
        createdAtMs: Int64,
        index: Int,
        fileExtension: String
    ) -> String? {
        let input: [String: Any] = [
            "kind": kind, "organizationId": organizationId, "userId": userId, "auditId": auditId,
            "createdAtMs": createdAtMs, "index": index, "extension": fileExtension,
        ]
        return callJSON("siteAuditPhotoObjectPath", arguments: [input]) as? String
    }

    /// `SITE_AUDIT_FIELD_LIMITS`: maximum characters of a NEW edit (title 120, location 120, assignee 80,
    /// comments 2000, annotations 2000, customTitle 120; personal audits jobNumber 60, jobName 200). Stored longer
    /// text is never cut.
    nonisolated static var siteAuditFieldLimits: [String: Int] {
        constant("SITE_AUDIT_FIELD_LIMITS", as: [String: Int].self) ?? [:]
    }

    /// `SITE_AUDIT_FIELD_LABELS[field]`: the shared label (Title, Location, Assignee, Comments, Annotations,
    /// "Title (optional)" for the audit's custom title), the same words on both apps and in the report.
    nonisolated static func siteAuditFieldLabel(_ field: String) -> String? {
        constant("SITE_AUDIT_FIELD_LABELS", as: [String: String].self)?[field]
    }

    /// `siteAuditFieldCounter(field, value, { stored })` → "34 / 120", over, blocksSave.
    nonisolated static func siteAuditFieldCounter(
        field: String,
        value: String,
        stored: String? = nil
    ) -> (label: String, over: Bool, blocksSave: Bool)? {
        var arguments: [Any] = [field, value]
        if let stored { arguments.append(["stored": stored]) }
        guard let row = callJSON("siteAuditFieldCounter", arguments: arguments) as? [String: Any],
              let label = row["label"] as? String else { return nil }
        return (label, (row["over"] as? Bool) ?? false, (row["blocksSave"] as? Bool) ?? false)
    }

    /// `siteAuditFieldLimitError(fields, stored)`: nil when the edit may be saved, else the message. A field
    /// unchanged from what is stored passes whatever its length (guardrail 3).
    nonisolated static func siteAuditFieldLimitError(_ fields: [String: String], stored: [String: String]? = nil) -> String? {
        var arguments: [Any] = [fields]
        if let stored { arguments.append(stored) }
        return callJSON("siteAuditFieldLimitError", arguments: arguments) as? String
    }

    /// RULEBOOK 1.181.0 `siteAuditPhotoStampText(takenAtMs, timeZone)`: what is printed on a job audit's photo
    /// ("21 Dec 2026, 14:05"), in the company's time zone. Nil when the script did not answer.
    nonisolated static func siteAuditPhotoStampText(
        takenAt: Date,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> String? {
        callJSON("siteAuditPhotoStampText", arguments: [takenAt.timeIntervalSince1970 * 1000, timeZone]) as? String
    }

    /// The shared fixture: `SITE_AUDIT_REPORT_FIXTURE_INPUTS` and `SITE_AUDIT_REPORT_FIXTURE_EXPECTED`.
    nonisolated static func siteAuditReportFixture() -> (inputs: [[String: Any]], expected: [[String: Any]])? {
        guard let inputs = callJSON("siteAuditReportFixtureForApps", arguments: []) as? [String: Any],
              let rows = inputs["inputs"] as? [[String: Any]],
              let expected = inputs["expected"] as? [[String: Any]] else { return nil }
        return (rows, expected)
    }
}

/// The size and JPEG quality a photo is stored or drawn at (RULEBOOK 1.187.0, point 165).
nonisolated struct RulebookPhotoSpec: Decodable, Equatable, Sendable {
    let maxLongEdge: Double
    let quality: Double
}

extension CanonicalBusinessEngine {
    /// `SITE_AUDIT_PHOTO_SPEC`, `SITE_AUDIT_PDF_PHOTO_SPEC`; the same figures when the script did not answer.
    nonisolated static func photoSpec(_ name: String, maxLongEdge: Double, quality: Double) -> RulebookPhotoSpec {
        constant(name, as: RulebookPhotoSpec.self) ?? RulebookPhotoSpec(maxLongEdge: maxLongEdge, quality: quality)
    }

    /// `PROFILE_PHOTO_PHONE_REDRAW.maxLongEdge`: a profile photo is redrawn at most this many pixels wide or high.
    nonisolated static let profilePhotoMaxLongEdge: Double =
        constant("PROFILE_PHOTO_PHONE_REDRAW", as: RulebookPhotoRedraw.self)?.maxLongEdge ?? 512
}

private nonisolated struct RulebookPhotoRedraw: Decodable, Sendable {
    let maxLongEdge: Double
}
