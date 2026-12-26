//
//  Rulebook+FigureDates.swift
//  Project Planner
//
//  RULEBOOK 1.190.0 §1 (web `lib/canonical/figureDates.ts`): a stored date no calendar has, such as a time saved in
//  nanoseconds, never stops a list, and never gives a pay figure either. Whoever works out pay asks
//  `CanonicalBusinessEngine.recordDatesOffCalendar` for each record first, and `employmentTypeChangeUnread` for each person;
//  true is a read that failed, said in the words the screen has for one.
//

import FirebaseFirestore
import Foundation

extension CanonicalBusinessEngine {
    /// `STORED_DATE_UNREAD_MESSAGE`: said when no longer text names the records.
    nonisolated static let storedDateUnreadMessage: String = constant("STORED_DATE_UNREAD_MESSAGE", as: String.self)
        ?? "A stored date could not be read."

    /// `recordDatesOffCalendar(collection, data)`: a stored record of the collection (a timesheet is in `settings`) has a day
    /// its figures need, on no calendar. `data` is the document as Firestore returned it.
    nonisolated static func recordDatesOffCalendar(_ collection: String, data: [String: Any]) -> Bool {
        guard FigureDates.mayHoldOne(data),
              let row = FirebaseBackend.firestoreJSON(FigureDates.withoutLongText(data)) as? [String: Any] else { return false }
        return callJSON("recordDatesOffCalendar", arguments: [collection, row]) as? Bool ?? false
    }

    /// `employmentTypeChangeUnread(person)`: a change of employment type is stored and its day is on no calendar, so which
    /// type a day had is not known and nobody works out their pay.
    @MainActor static func employmentTypeChangeUnread(_ user: AppUser) -> Bool {
        guard user.employmentTypeTransitionFrom != nil else { return false }
        return callJSON("employmentTypeChangeUnread", arguments: [user.overtimeEmploymentPayload]) as? Bool ?? false
    }
}

nonisolated enum FigureDates {
    /// Whether the rule has to be asked. Firestore keeps a time inside the years 0001 to 9999, so only a day stored another
    /// way (a large number, or text) can be on no calendar; nearly every record holds none, so a company's thousands of
    /// bookings are not each sent to the script.
    static func mayHoldOne(_ value: Any) -> Bool {
        switch value {
        case is Timestamp, is Date, is NSNull: return false
        case let map as [String: Any]: return map.values.contains { mayHoldOne($0) }
        case let list as [Any]: return list.contains { mayHoldOne($0) }
        // Smaller than this a number is on the calendar whichever way it is read (seconds or milliseconds): hours, rates.
        case let number as NSNumber: return abs(number.doubleValue) > 62_167_219_200
        case let text as String:
            // The two ways a year past 9999 or before 0000 is written: with a sign, or with five digits ("12026-01-05").
            return text.hasPrefix("+") || text.hasPrefix("-")
                || (text.prefix(6).last == "-" && text.prefix(5).allSatisfy(\.isNumber) && text.prefix(5).count == 5)
        default: return false
        }
    }

    /// The record without its long texts (a signature's picture): no date is that long.
    static func withoutLongText(_ value: Any) -> Any {
        if let map = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, entry) in map {
                if let text = entry as? String, text.utf8.count > 100 { continue }
                out[key] = withoutLongText(entry)
            }
            return out
        }
        if let list = value as? [Any] { return list.map { withoutLongText($0) } }
        return value
    }

    /// The collection's records with such a day, as far as each knows whose it is and when.
    static func unread(_ collection: String, _ records: [[String: Any]]) -> [UnreadDateRecord] {
        records.filter { CanonicalBusinessEngine.recordDatesOffCalendar(collection, data: $0) }
            .map { UnreadDateRecord(collection, data: $0) }
    }

    /// Any of a collection's records.
    static func anyUnread(_ collection: String, _ records: [[String: Any]]) -> Bool {
        records.contains { CanonicalBusinessEngine.recordDatesOffCalendar(collection, data: $0) }
    }

    /// The failed read a screen or a report is told of, with whose record it is.
    @MainActor static func unreadError(_ records: [UnreadDateRecord]) -> NSError {
        NSError(domain: errorDomain, code: 0, userInfo: [NSLocalizedDescriptionKey: unreadText(records)])
    }

    /// "A stored date could not be read (booking of Al Lee)." The first record somebody is known for, and how many more.
    @MainActor static func unreadText(_ records: [UnreadDateRecord]) -> String {
        let message = CanonicalBusinessEngine.storedDateUnreadMessage
        guard let shown = records.first(where: { $0.personName != nil }) ?? records.first else { return message }
        let more = records.count > 1 ? " and \(records.count - 1) more" : ""
        let base = message.hasSuffix(".") ? String(message.dropLast()) : message
        return "\(base) (\(shown.text)\(more))."
    }

    /// A screen's own words for a read that failed, with whose record it is when that is why.
    static func message(_ message: String, _ error: Error) -> String {
        isUnreadError(error) ? "\(message) \(error.localizedDescription)" : message
    }

    static func isUnreadError(_ error: Error) -> Bool { (error as NSError).domain == errorDomain }

    private static let errorDomain = "FigureDates"
}

/// One stored record with a day no calendar has: which kind, whose, and the day it is of where another field of it knows one.
nonisolated struct UnreadDateRecord: Equatable, Sendable {
    let collection: String
    /// The ids the record names its person by.
    let personIds: [String]
    let dayKey: String?

    init(_ collection: String, data: [String: Any]) {
        self.collection = collection
        personIds = ["personUserId", "userId", "operativeId"].compactMap { data[$0] as? String }.filter { !$0.isEmpty }
        let written = ["effectiveDayKey", "weekStartKey"].compactMap { data[$0] as? String }
            .first { OrganizationRulebookContext.date(fromDayKey: $0).map(OrganizationRulebookContext.dayKey) == $0 }
        let other = ["weekStart", "startDate", "endDate", "weekEnd"].compactMap { data[$0] as? Timestamp }.first
        dayKey = written ?? other.map { OrganizationRulebookContext.dayKey($0.dateValue()) }
    }

    /// The person of the open company it names, by any id of theirs, else the operative row.
    @MainActor var personName: String? {
        for id in personIds.map({ $0.lowercased() }) {
            let user = RulebookRosterSnapshot.users.first { user in
                ([user.id] + user.formerUserIds + user.sameEmailUserIds).contains { $0.lowercased() == id }
            }
            let name = (user?.fullName ?? StoredDateReads.operativeNames[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        return nil
    }

    @MainActor var text: String {
        var text = Self.kinds[collection] ?? "record"
        if let personName { text += " of \(personName)" }
        if let dayKey, let day = OrganizationRulebookContext.date(fromDayKey: dayKey) {
            text += ", \(AnnualLeaveNoticeText.abbreviatedDay(day))"
        }
        return text
    }

    private static let kinds = [
        "bookings": "booking", "managerSiteBookings": "manager's day", "subcontractorBookings": "sub contractor booking",
        "holidayBookings": "annual leave", "operativeDayRateHistory": "pay rate", "settings": "timesheet",
        "priceWorkItems": "price work item", "expenseItems": "expense",
    ]
}

/// The company's lists (bookings, managers' days, sub contractor bookings, annual leave, pay rates, claims) whose last
/// whole read held a day no calendar has. The lists show the others; no pay is worked out from them (`PayInputsLoad.periodBookings`, `ReportReads`).
@MainActor
enum StoredDateReads {
    private static var unread: [String: [UnreadDateRecord]] = [:]
    /// The names on the operatives list, by document id in lower case (`OperativeStore`): a booking may name only that row.
    static var operativeNames: [String: String] = [:]

    private static func key(_ collection: String, _ organizationId: String) -> String {
        "\(normalizedOrganizationId(organizationId).lowercased())|\(collection)"
    }

    /// Every record of one whole read of the collection.
    static func note(_ collection: String, organizationId: String, records: [[String: Any]]) {
        let found = FigureDates.unread(collection, records)
        unread[key(collection, organizationId)] = found.isEmpty ? nil : found
    }

    static func hasUnread(_ collection: String, organizationId: String?) -> Bool {
        guard let organizationId else { return false }
        return unread[key(collection, organizationId)] != nil
    }

    /// `message`, and whose record it is when one of these lists was not read because of such a day.
    static func adding(to message: String, _ collections: [String], organizationId: String?, also more: [UnreadDateRecord] = []) -> String {
        guard let organizationId else { return message }
        let records = collections.flatMap { unread[key($0, organizationId)] ?? [] } + more
        return records.isEmpty ? message : "\(message) \(FigureDates.unreadText(records))"
    }
}
