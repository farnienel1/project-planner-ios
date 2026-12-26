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

    /// "A stored date could not be read (booking of Al Lee)." The first record somebody is known for, and how many more, of
    /// the ones the signed-in person may be told of (`UnreadDateReader`). None: `STORED_DATE_UNREAD_MESSAGE` alone.
    @MainActor static func unreadText(_ records: [UnreadDateRecord]) -> String {
        let message = CanonicalBusinessEngine.storedDateUnreadMessage
        guard !records.isEmpty, let reader = UnreadDateReader.current else { return message }
        let told = records.filter { reader.mayBeTold(of: $0) }
        guard let shown = told.first(where: { $0.personName != nil }) ?? told.first else { return message }
        let more = told.count > 1 ? " and \(told.count - 1) more" : ""
        let base = message.hasSuffix(".") ? String(message.dropLast()) : message
        return "\(base) (\(shown.text)\(more))."
    }

    /// A screen's own words for a read that failed, with whose record it is when that is why and the signed-in person may
    /// be told; else those words alone.
    static func message(_ message: String, _ error: Error) -> String {
        isUnreadError(error) ? adding(error.localizedDescription, to: message) : message
    }

    static func adding(_ unreadText: String, to message: String) -> String {
        unreadText == CanonicalBusinessEngine.storedDateUnreadMessage ? message : "\(message) \(unreadText)"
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
            .first { $0.count == 10 && OrganizationRulebookContext.date(fromDayKey: $0).map(OrganizationRulebookContext.dayKey) == $0 }
        let other = ["weekStart", "startDate", "endDate", "weekEnd"].compactMap { data[$0] as? Timestamp }.first
        dayKey = written ?? other.map { OrganizationRulebookContext.dayKey($0.dateValue()) }
    }

    /// The person of the open company it names, by any id of theirs, else the operative row.
    @MainActor var personName: String? {
        for id in personIds.map({ $0.lowercased() }) {
            let name = (Self.listedUser(id)?.fullName ?? StoredDateReads.operativeNames[id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty { return name }
        }
        return nil
    }

    /// The person on the people list with this id (lower case), an earlier one of theirs included.
    @MainActor static func listedUser(_ id: String) -> AppUser? {
        RulebookRosterSnapshot.users.first { user in
            ([user.id] + user.formerUserIds + user.sameEmailUserIds).contains { $0.lowercased() == id }
        }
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

/// Who a message about such a record is for. It names a record to the person themself and to whoever the rulebook lets see
/// it: that pay (`canViewPersonPay`), or everybody's bookings (`readsEveryBooking`).
@MainActor
struct UnreadDateReader {
    private let row: [String: Any]
    private let roster: [[String: Any]]
    private let ownIds: Set<String>
    private let readsEveryBooking: Bool

    /// The signed-in person, once their profile in the open company is in: a visitor's first one has the level they have in
    /// their own company. Nil: nobody is named.
    static var current: UnreadDateReader? {
        guard let person = SiteAuditVisibility.signedInPerson,
              organizationIdsMatch(person.organizationId, OrganizationRulebookContext.organizationId) else { return nil }
        return UnreadDateReader(person, bookings: JobAccessContext.readViewer, ownBookingIds: JobAccessContext.ownBookingIds)
    }

    init(_ person: AppUser, bookings viewer: JobAccessViewer?, ownBookingIds: [String]) {
        var row = person.payAccessSubject
        row["isPlatformOwner"] = CanonicalBusinessEngine.isPlatformOwnerEmail(person.email)
        self.row = row
        roster = RulebookRosterSnapshot.users.map(\.payAccessSubject)
        let ids = CanonicalBusinessEngine.personIdSet(person: row, roster: roster) ?? [person.id]
        ownIds = Set((ids + ownBookingIds).map { $0.lowercased() })
        readsEveryBooking = viewer.map { CanonicalBusinessEngine.readsEveryBooking($0) } ?? false
    }

    func mayBeTold(of record: UnreadDateRecord) -> Bool {
        let ids = record.personIds.map { $0.lowercased() }
        if let id = ids.first, ownIds.contains(id) { return true }
        switch record.collection {
        case "bookings", "managerSiteBookings", "subcontractorBookings", "holidayBookings": return readsEveryBooking
        // A line manager never sees when a rate changed (§8), but does see the timesheets and claims they review.
        case "operativeDayRateHistory": return maySeePay(of: ids, .profile)
        default: return maySeePay(of: ids, .timesheetReview)
        }
    }

    private func maySeePay(of ids: [String], _ context: RulebookPayViewContext) -> Bool {
        guard let subject = paySubject(ids) else {
            // Nobody listed has that id: only for who sees everybody's pay.
            return CanonicalBusinessEngine.payProfileReadPlan(viewer: row, subjects: [], roster: roster) == .all
        }
        return CanonicalBusinessEngine.canViewPersonPay(viewer: row, subject: subject, roster: roster, context: context)
    }

    /// The person the record names, as `canViewPersonPay` reads one: from the people list, else an Operatives entry with no account.
    private func paySubject(_ ids: [String]) -> [String: Any]? {
        for id in ids {
            if let user = UnreadDateRecord.listedUser(id) { return user.payAccessSubject }
        }
        return CanonicalBusinessEngine.catalogueOperativePaySubjects(operatives: RulebookCatalogueOperativeSnapshot.rows, roster: roster)
            .first { ids.contains(($0["id"] as? String ?? "").lowercased()) }
    }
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

    /// `message`, and whose record it is when one of these lists was not read because of such a day and the signed-in person
    /// may be told.
    static func adding(to message: String, _ collections: [String], organizationId: String?, also more: [UnreadDateRecord] = []) -> String {
        guard let organizationId else { return message }
        let records = collections.flatMap { unread[key($0, organizationId)] ?? [] } + more
        return FigureDates.adding(FigureDates.unreadText(records), to: message)
    }
}
