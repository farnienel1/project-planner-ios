//
//  WeeklyReportTimesheetFeed.swift
//  Project Planner
//
//  RULEBOOK 1.150.0 §7 (web `lib/weekly-report/loadTimesheetFeed.ts`): the Weekly report's timesheet figures. Which
//  people's timesheets are read is `weeklyReportTimesheetReads`, asked pay run by pay run; what each stored timesheet
//  adds to the report is `weeklyReportTimesheetInputs`. This file maps the app's models into the script's plain input
//  and keeps its answer. Only documents read from Firestore go in, never this phone's own copies. Nothing is written.
//

import Foundation
import FirebaseFirestore

struct WeeklyReportTimesheetFeed {
    /// One price work or expense line of an approved week.
    struct MoneyLine {
        let personName: String
        let title: String
        let jobNumber: String
        let date: Date
        let details: String
        let amount: Double
    }

    /// The approved weeks as the rulebook answered them: one per person (accounts sharing an email are already
    /// merged), `timesheetWeeks` of `weeklyReportPayRows`.
    var weeks: [[String: Any]] = []
    /// RULEBOOK 1.51.0 §7 (Q2): each person's payment runs overlapping the range, for the invoice check line
    /// (`WeeklyReportPaySheet`, `sheets` of `weeklyReportPayRows`), as the rulebook answered them.
    var sheets: [[String: Any]] = []
    /// RULEBOOK 1.46.0: the rulebook could not work out somebody's timesheet. The report stops with this message and
    /// never prices that week from live bookings. Nil when every timesheet was read.
    var calculationFailedMessage: String? = nil

    static let empty = WeeklyReportTimesheetFeed()

    // MARK: What the report prints

    /// RULEBOOK 1.22.0 §7 `timesheetFeedMoneyLines`: price work (`priceWork`) or expenses (`expenses`) in the range,
    /// declined and amounts of 0.0001 or less out. Nil when the script did not answer.
    func moneyLines(_ kind: String, startDayKey: String, endDayKey: String) -> [MoneyLine]? {
        guard !weeks.isEmpty else { return [] }
        guard let rows = CanonicalBusinessEngine.timesheetFeedMoneyLines(
            weeks: weeks,
            kind: kind,
            startDayKey: startDayKey,
            endDayKey: endDayKey,
            timeZone: OrganizationRulebookContext.timeZoneIdentifier
        ) else { return nil }
        var out: [MoneyLine] = []
        for row in rows {
            guard let index = (row["weekIndex"] as? NSNumber)?.intValue, weeks.indices.contains(index),
                  let line = row["line"] as? [String: Any],
                  let dateText = line["date"] as? String,
                  let date = CanonicalBusinessEngine.date(fromIso: dateText),
                  let amount = (line["amount"] as? NSNumber)?.doubleValue else { return nil }
            out.append(
                MoneyLine(
                    personName: weeks[index]["personName"] as? String ?? "",
                    title: line["title"] as? String ?? "",
                    jobNumber: line["jobNumber"] as? String ?? "",
                    date: date,
                    details: line["details"] as? String ?? "",
                    amount: amount
                )
            )
        }
        return out
    }

    // MARK: The rulebook's input

    struct Sources {
        /// Every users document of the organisation, with the pay loaded for them.
        var users: [AppUser]
        var operatives: [Operative]
        /// The documents read for `reads(...)`, whole and in any order.
        var storedSheets: [StoredReportDocument]
        /// Every labour and manager site booking the app holds (anyone's).
        var bookings: [Booking]
        var managerBookings: [ManagerSiteBooking]
        /// Projects first, then small works.
        var jobs: [Project]
        var history: OperativeDayRateHistoryCollection
        /// The working-hours state (`openOrganizationPayrollPolicyState`).
        var policyState: [String: Any]
        var invoicing: OrganizationInvoicingSettings
        var startDayKey: String
        var endDayKey: String
        /// `bookingsCoverFromDayKey(...)`.
        var bookingsCoverFromDayKey: String?
        var now: Date = Date()
    }

    /// `weeklyReportTimesheetReads`: whose timesheets the report reads, with the name a failed read is shown under.
    /// Everyone with a timesheet for a pay run that touches the range, so somebody who changed to or from PAYE still
    /// has the self-employed part read (owner 23 Dec, D-Q2). Nil when the script did not answer.
    static func reads(
        users: [AppUser],
        startDayKey: String,
        endDayKey: String,
        invoicing: OrganizationInvoicingSettings
    ) -> [ReportReads.Person]? {
        guard let invoicingRow = CanonicalBusinessEngine.invoicingJSON(invoicing) else { return nil }
        let input: [String: Any] = [
            "users": users.map { userJSON($0) },
            "range": ["startDayKey": startDayKey, "endDayKey": endDayKey],
            "invoicing": invoicingRow,
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
        ]
        guard let rows = CanonicalBusinessEngine.callJSON("weeklyReportTimesheetReads", arguments: [input]) as? [[String: Any]] else {
            return nil
        }
        let usersById = Dictionary(users.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return rows.compactMap { row in
            guard let personId = row["personId"] as? String, let userIds = row["userIds"] as? [String] else { return nil }
            return ReportReads.Person(name: usersById[personId].map { ReportReads.personName($0) } ?? personId, userIds: userIds)
        }
    }

    /// `weeklyReportTimesheetInputs`: the weeks and sheets the report prices. When the script could not work a
    /// timesheet out, no weeks and `calculationFailedMessage`. The same for a sheet with a day no calendar has (RULEBOOK
    /// 1.190.0 §1): the script reads past it, and the report would leave the sheet out without a word.
    static func make(_ s: Sources) -> WeeklyReportTimesheetFeed {
        guard !FigureDates.anyUnread("settings", s.storedSheets.map(\.data)),
              let argument = inputJSON(s),
              let answer = CanonicalBusinessEngine.callJSON("weeklyReportTimesheetInputs", arguments: [argument]) as? [String: Any],
              let weeks = answer["weeks"] as? [[String: Any]],
              let sheets = answer["sheets"] as? [[String: Any]] else {
            return WeeklyReportTimesheetFeed(calculationFailedMessage: TimesheetPayrollSummary.calculationFailedMessage)
        }
        return WeeklyReportTimesheetFeed(weeks: weeks, sheets: sheets)
    }

    /// The plain `WeeklyReportTimesheetInputsInput`. Nil when the payment-run settings do not encode.
    static func inputJSON(_ s: Sources) -> [String: Any]? {
        guard let invoicingRow = CanonicalBusinessEngine.invoicingJSON(s.invoicing) else { return nil }
        return [
            "users": usersJSON(s.users),
            "operatives": s.operatives.map { operativeJSON($0) },
            "storedSheets": s.storedSheets.map { storedSheetJSON($0) },
            "bookings": s.bookings.map { bookingJSON($0) },
            "managerSiteBookings": s.managerBookings.map { managerBookingJSON($0) },
            "jobs": jobsJSON(s),
            "payRateHistory": s.history.allEntries.map { historyJSON($0) },
            "policyState": s.policyState,
            "invoicing": invoicingRow,
            "range": ["startDayKey": s.startDayKey, "endDayKey": s.endDayKey],
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
            "bookingsCoverFromDayKey": RulebookJSON.orNull(s.bookingsCoverFromDayKey),
            "nowMs": milliseconds(s.now),
        ]
    }

    /// The first organisation day from which both booking stores hold every booking ("" = the whole history), as web
    /// `bookingsCoveredFromDayKey`. Nil when either holds none of this organisation's yet: a signed timesheet is then
    /// never read as having changed bookings.
    static func bookingsCoverFromDayKey(organizationId: String, coverages: [BookingServerCoverage?]) -> String? {
        var from = ""
        for coverage in coverages {
            guard let coverage, coverage.organizationId == organizationId else { return nil }
            guard let start = coverage.fromDate else { continue }
            // A read that starts part-way through a day holds whole days only from the next one.
            let calendar = OrganizationRulebookContext.calendar
            let day = calendar.startOfDay(for: start)
            let firstWholeDay = day < start ? calendar.date(byAdding: .day, value: 1, to: day) ?? start : day
            from = max(from, OrganizationRulebookContext.dayKey(firstWholeDay))
        }
        return from
    }

    // MARK: Models as the rulebook reads them

    private static func milliseconds(_ date: Date) -> Double {
        (date.timeIntervalSince1970 * 1000).rounded()
    }

    private static func userJSON(_ user: AppUser) -> [String: Any] {
        var row = user.payAccessSubject
        for (key, value) in user.overtimeEmploymentPayload { row[key] = value }
        row["firstName"] = user.firstName
        row["surname"] = user.surname
        row["tradeTypePreset"] = RulebookJSON.orNull(user.tradeTypePreset)
        row["tradeTypeCustom"] = RulebookJSON.orNull(user.tradeTypeCustom)
        row["payBasis"] = RulebookJSON.orNull(user.payBasis)
        row["dayRate"] = RulebookJSON.orNull(user.dayRate)
        row["hourlyRate"] = RulebookJSON.orNull(user.hourlyRate)
        return row
    }

    /// `WeeklyReportTimesheetUser` rows. Who signs their own timesheet is `timesheetSelfSigned`, worked out here with
    /// the whole roster as web passes it.
    private static func usersJSON(_ users: [AppUser]) -> [[String: Any]] {
        let roster = RulebookPeople.roster(users)
        return users.map { user in
            var row = userJSON(user)
            row["timesheetSelfSigned"] = RulebookJSON.orNull(
                CanonicalBusinessEngine.timesheetSelfSigned(user: RulebookPeople.person(user), roster: roster)
            )
            // RULEBOOK 1.191.0 §7, §8: somebody whose own company is another one (`ownCompanyIsAnother`), as on their
            // timesheet: what they signed is not priced again at the rate this company has today.
            if user.otherCompanyPay != nil { row["otherCompanyPerson"] = true }
            return row
        }
    }

    private static func operativeJSON(_ operative: Operative) -> [String: Any] {
        [
            "id": operative.documentId,
            "email": operative.email,
            "firstName": operative.firstName,
            "lastName": operative.lastName,
            "isActive": operative.isActive,
            "linkedUserId": RulebookJSON.orNull(operative.linkedUserId),
            "payBasis": RulebookJSON.orNull(operative.payBasis),
            "dayRate": RulebookJSON.orNull(operative.dayRate),
            "hourlyRate": RulebookJSON.orNull(operative.hourlyRate),
            "tradeTypePreset": RulebookJSON.orNull(operative.tradeTypePreset),
            "tradeTypeCustom": RulebookJSON.orNull(operative.tradeTypeCustom),
            "skills": operative.skills.sorted(),
            // Only their counts are read, to choose between two rows on one email.
            "qualifications": operative.qualifications.map { $0.id },
            "qualificationCertificateURLs": operative.qualificationCertificateURLs,
            "qualificationExpiryDates": operative.qualificationExpiryDates.mapValues { milliseconds($0) },
            "updatedAt": milliseconds(operative.updatedAt),
        ]
    }

    /// The stored document whole, without the signature pictures: the rule leaves them out of a report, and they are
    /// most of a timesheet's size.
    static func storedSheetJSON(_ document: StoredReportDocument) -> [String: Any] {
        var data = document.data
        data.removeValue(forKey: "operativeSignatureImageBase64")
        data.removeValue(forKey: "managerSignatureImageBase64")
        return ["id": document.id, "data": CanonicalBusinessEngine.peopleDocumentJSON(instantsAsMilliseconds(data))]
    }

    /// Every stored moment as epoch milliseconds, exactly as web reads it (as seconds and nanoseconds, the rule reads
    /// the signing moments without their milliseconds).
    private static func instantsAsMilliseconds(_ map: [String: Any]) -> [String: Any] {
        map.mapValues { instantAsMilliseconds($0) }
    }

    private static func instantAsMilliseconds(_ value: Any) -> Any {
        if let timestamp = value as? Timestamp {
            return Double(timestamp.seconds) * 1000 + Double(timestamp.nanoseconds / 1_000_000)
        }
        if let map = value as? [String: Any] { return instantsAsMilliseconds(map) }
        if let list = value as? [Any] { return list.map { instantAsMilliseconds($0) } }
        return value
    }

    private static func bookingJSON(_ booking: Booking) -> [String: Any] {
        [
            "id": booking.documentKey,
            "operativeId": booking.storedOperativeId,
            "projectId": booking.storedProjectId,
            "date": milliseconds(booking.date),
            "timeSlot": booking.timeSlot.rawValue,
            "status": booking.status.rawValue,
            "workStartTime": RulebookJSON.orNull(booking.workStartTime),
            "workEndTime": RulebookJSON.orNull(booking.workEndTime),
            "isBreakRemoved": booking.isBreakRemoved,
            "otMultiplierOverride": RulebookJSON.orNull(booking.otMultiplierOverride),
            "createdAt": milliseconds(booking.createdAt),
            "updatedAt": milliseconds(booking.updatedAt),
            "restoredFrom": RulebookJSON.orNull(booking.restoredFrom),
        ]
    }

    private static func managerBookingJSON(_ booking: ManagerSiteBooking) -> [String: Any] {
        [
            "id": booking.documentKey,
            "userId": booking.userId,
            "date": milliseconds(booking.date),
            "timeSlot": booking.timeSlot.rawValue,
            "locationType": booking.locationType.rawValue,
            "locationId": RulebookJSON.orNull(booking.storedLocationId),
            "customLocationName": RulebookJSON.orNull(booking.customLocationName),
            "workStartTime": RulebookJSON.orNull(booking.workStartTime),
            "workEndTime": RulebookJSON.orNull(booking.workEndTime),
            "isBreakRemoved": booking.isBreakRemoved,
            "otMultiplierOverride": RulebookJSON.orNull(booking.otMultiplierOverride),
            "createdAt": milliseconds(booking.createdAt),
            "updatedAt": milliseconds(booking.updatedAt),
            "restoredFrom": RulebookJSON.orNull(booking.restoredFrom),
        ]
    }

    /// Projects and small works by document id. A booking that stores its job's id in another spelling (letter case)
    /// still finds the job, as everywhere else in the app.
    private static func jobsJSON(_ s: Sources) -> [[String: Any]] {
        func row(_ id: String, _ job: Project) -> [String: Any] {
            ["id": id, "jobNumber": job.jobNumber, "siteName": job.siteName]
        }
        var rows = s.jobs.map { row($0.documentId, $0) }
        var ids = Set(s.jobs.map(\.documentId))
        let jobsById = Dictionary(s.jobs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for booking in s.bookings {
            if let job = jobsById[booking.projectId], ids.insert(booking.storedProjectId).inserted {
                rows.append(row(booking.storedProjectId, job))
            }
        }
        for booking in s.managerBookings {
            if let locationId = booking.locationId, let storedId = booking.storedLocationId,
               let job = jobsById[locationId], ids.insert(storedId).inserted {
                rows.append(row(storedId, job))
            }
        }
        return rows
    }

    private static func historyJSON(_ entry: OperativeDayRateHistoryEntry) -> [String: Any] {
        [
            "id": entry.documentId ?? entry.id.uuidString,
            "userId": RulebookJSON.orNull(entry.userId),
            "operativeId": RulebookJSON.orNull(entry.operativeIdRaw ?? entry.operativeId?.uuidString),
            "dayRate": RulebookJSON.orNull(entry.dayRate.flatMap { $0.isFinite ? $0 : nil }),
            "payBasis": RulebookJSON.orNull(entry.payBasis),
            "effectiveAt": CanonicalBusinessEngine.isoString(from: entry.effectiveAt),
            "createdAt": CanonicalBusinessEngine.isoString(from: entry.createdAt),
        ]
    }
}
