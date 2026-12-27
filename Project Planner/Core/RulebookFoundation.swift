//
//  RulebookFoundation.swift
//  Project Planner
//
//  Shared plumbing for rulebook 1.1.0 (docs/RULEBOOK.md §1, §4.2). Every value here comes from the
//  packed script through CanonicalBusinessEngine; nothing is decided in Swift.
//

import Foundation
import FirebaseFirestore

/// The signed-in organisation's business time zone and currency, cached for code that is not on
/// the main actor. `FirebaseBackend.currentOrganization` updates it on every change.
nonisolated enum OrganizationRulebookContext {
    /// `organizationTimeZone(countryCode)`. Europe/London until an organisation is loaded.
    nonisolated(unsafe) private(set) static var timeZoneIdentifier = "Europe/London"
    /// `resolveOrganizationCurrency`-equivalent input: the saved code, else `defaultCurrencyForCountry`.
    nonisolated(unsafe) private(set) static var currencyCode = "GBP"
    /// The organisation's `annualLeaveDefaults` (§4.4), which `CanonicalBusinessEngine.parseUserDocument` applies to a user document
    /// with no leave fields. Nil until an organisation is loaded (the rulebook default then applies).
    nonisolated(unsafe) private(set) static var annualLeaveDefaults: OrganizationAnnualLeaveDefaults? = nil
    /// The open organisation's document id (trimmed), or nil before one is loaded. Device caches that hold one
    /// company's data (timesheet drafts) put it in their keys so another company never reads them (§1).
    nonisolated(unsafe) private(set) static var organizationId: String? = nil
    /// RULEBOOK 1.28.0: the open organisation's `creatorUserId` (from the live organisation listener), for
    /// `isOrganizationSuperAdmin` — the creator is the Super Admin even without the `isSuperAdmin` flag. Nil until an
    /// organisation is loaded.
    nonisolated(unsafe) private(set) static var creatorUserId: String? = nil
    /// The open organisation's stored working-hours fields (`payrollTimePolicy`, `payrollTimePolicyPrior`,
    /// `payrollTimePolicyEffectiveFrom`, `payrollTimePolicyScheduled`, 1.19.0 `payrollTimePolicyHistory` and
    /// `payrollTimePolicyRevision`) in the raw document shape the script reads
    /// (`CanonicalBusinessEngine.payrollPolicyDocument`), so a
    /// booking picker can ask for the rules in effect on each selected day (web `livePayrollState`). Nil until an
    /// organisation is loaded.
    nonisolated(unsafe) private(set) static var payrollPolicyDocument: [String: Any]? = nil
    /// `payrollPolicyDocument` as sorted-key JSON text: the memo key for answers read from it (RULEBOOK 1.19.0 history
    /// and revision included). Nil until an organisation is loaded.
    nonisolated(unsafe) private(set) static var payrollPolicyDocumentKey: String? = nil

    @MainActor static func update(from org: Organization?) {
        let country = org?.countryCode ?? "GB"
        timeZoneIdentifier = CanonicalBusinessEngine.callJSON("organizationTimeZone", arguments: [country]) as? String
            ?? "Europe/London"
        var doc: [String: Any] = ["countryCode": country]
        if let code = org?.settings.currencyCode, !code.isEmpty { doc["currencyCode"] = code }
        currencyCode = CanonicalBusinessEngine.callJSON("resolveOrganizationCurrency", arguments: [doc]) as? String
            ?? "GBP"
        annualLeaveDefaults = org?.settings.annualLeaveDefaults
        let orgId = org?.firestoreDocumentId.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let previousOrganizationId = organizationId
        organizationId = orgId.isEmpty ? nil : orgId
        let creator = org?.creatorUserId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let nextCreator: String? = creator.isEmpty ? nil : creator
        let identityChanged = nextCreator != creatorUserId || previousOrganizationId != organizationId
        creatorUserId = nextCreator
        // RULEBOOK 1.28.0: who is this organisation's Super Admin changed — self-sign answers are read again.
        if identityChanged { RulebookRosterSnapshot.invalidateAnswers() }
        payrollPolicyDocument = org.map { PayrollTimePolicyCatalog.payrollPolicyDocument(for: $0) }
        payrollPolicyDocumentKey = payrollPolicyDocument.flatMap { document in
            guard JSONSerialization.isValidJSONObject(document),
                  let bytes = try? JSONSerialization.data(withJSONObject: document, options: [.sortedKeys]) else { return nil }
            return "\(timeZoneIdentifier)|" + (String(data: bytes, encoding: .utf8) ?? "")
        }
    }

    static var timeZone: TimeZone {
        TimeZone(identifier: timeZoneIdentifier) ?? TimeZone(identifier: "Europe/London") ?? TimeZone(secondsFromGMT: 0)!
    }

    /// Gregorian, Monday-first calendar in the organisation zone (§1: one business time zone, week starts Monday).
    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        calendar.locale = Locale(identifier: "en_GB")
        calendar.firstWeekday = 2
        calendar.minimumDaysInFirstWeek = 4
        return calendar
    }

    /// `YYYY-MM-DD` for `date` in the organisation zone.
    static func dayKey(_ date: Date) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Organisation-zone midnight for a `YYYY-MM-DD` key.
    static func date(fromDayKey key: String) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var components = DateComponents()
        components.year = parts[0]
        components.month = parts[1]
        components.day = parts[2]
        return calendar.date(from: components)
    }

    /// The instant a date picker's day is stored as: midnight of that day in the organisation zone, as web and Android
    /// write it. `stored` is the value the screen opened with: while the day is still the same it is kept exactly.
    static func pickedDay(_ picked: Date, stored: Date?) -> Date {
        if let stored, dayKey(stored) == dayKey(picked) { return stored }
        return calendar.startOfDay(for: picked)
    }
}

/// A date in the company's time zone (RULEBOOK §1: one business time zone per organisation). A booking, a day of leave
/// or a timesheet day is stored as midnight there, and `formatted(date:time:)` or `.dateTime` on their own write it in the
/// phone's zone: a phone west of the company showed the day before. The words stay the phone's own language.
/// `RulebookBypassGuardTests` refuses the zoneless ones.
extension Date {
    nonisolated func organizationText(date dateStyle: Date.FormatStyle.DateStyle, time timeStyle: Date.FormatStyle.TimeStyle) -> String {
        formatted(Date.FormatStyle(date: dateStyle, time: timeStyle, timeZone: OrganizationRulebookContext.timeZone))
    }
}

extension Date.FormatStyle {
    /// `.dateTime` in the company's time zone, for a chosen set of parts: `.organization.weekday(.abbreviated).day()`.
    nonisolated static var organization: Date.FormatStyle {
        Date.FormatStyle(timeZone: OrganizationRulebookContext.timeZone)
    }
}

/// `formatMoney(amount, currency)` (§4.2). Every organisation money figure goes through this.
nonisolated enum OrgMoney {
    static func format(_ amount: Double, currencyCode: String? = nil, decimals: Int = 2) -> String {
        let code = currencyCode ?? OrganizationRulebookContext.currencyCode
        if let text = CanonicalBusinessEngine.callJSON(
            "formatMoney", arguments: [amount.isFinite ? amount : 0, code, ["decimals": decimals]]
        ) as? String {
            return text
        }
        return String(format: "%.\(decimals)f", amount)
    }

    /// `currencySymbol(code)`, for input-field prefixes.
    static func symbol(currencyCode: String? = nil) -> String {
        let code = currencyCode ?? OrganizationRulebookContext.currencyCode
        return CanonicalBusinessEngine.callJSON("currencySymbol", arguments: [code]) as? String ?? code
    }

    /// `CURRENCY_OPTIONS`: `{ code, title, symbol }` for the organisation currency picker.
    static var options: [(code: String, title: String, symbol: String)] {
        let rows = CanonicalBusinessEngine.constant("CURRENCY_OPTIONS", as: [[String: String]].self) ?? []
        return rows.compactMap { row in
            guard let code = row["code"] else { return nil }
            return (code, row["title"] ?? code, row["symbol"] ?? code)
        }
    }
}

/// `writeMetadataFields(uid, "ios")` plus the server `updatedAt` (§1 "Writes carry metadata").
/// Merge into every partial update of a shared document.
nonisolated enum WriteMetadata {
    static func fields(userId: String?) -> [String: Any] {
        var fields: [String: Any] = ["updatedAt": FieldValue.serverTimestamp()]
        if let userId,
           let stamp = CanonicalBusinessEngine.callJSON("writeMetadataFields", arguments: [userId, "ios"]) as? [String: Any] {
            for (key, value) in stamp { fields[key] = value }
        }
        return fields
    }

    /// `data` with the metadata merged in (metadata never overrides a key the caller set, except `updatedAt`).
    static func stamped(_ data: [String: Any], userId: String?) -> [String: Any] {
        var out = data
        for (key, value) in fields(userId: userId) where key == "updatedAt" || out[key] == nil {
            out[key] = value
        }
        return out
    }
}

/// A document as it was read (`data` nil: there is none), so a transaction can tell whether somebody changed it since.
nonisolated struct StoredDocumentCopy: @unchecked Sendable {
    let data: [String: Any]?

    init(_ data: [String: Any]?) {
        self.data = data
    }

    func isSame(as now: [String: Any]?) -> Bool {
        guard let data, let now else { return data == nil && now == nil }
        return NSDictionary(dictionary: data).isEqual(to: now)
    }
}
