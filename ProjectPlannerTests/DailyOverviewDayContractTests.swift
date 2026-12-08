import XCTest
import FirebaseFirestore
@testable import Project_Planner

/// RULEBOOK 1.118.0 / 1.118.1 §6 (web P16): Daily Overview's whole day is the rulebook's `dailyOverviewDay`, with the
/// day's settings from `dailyOverviewSettings`. The 19 golden days are `CrossPlatformContract.json`
/// `dailyOverviewDays` (mirrored from web by `scripts/sync-rulebook-from-web.sh`).
///
/// - Steps 0–2 of web `docs/ios-handoff/p16-daily-overview.md`: the packed script and the Swift `Codable` shapes give
///   exactly `expected` for every golden day.
/// - `testOldSwiftScreenAgainstEngine` runs the iPhone's current Daily Overview maths (`LegacyDailyOverviewScreen`, a
///   copy of `DailyOverviewView` / `ProjectBookingCard` as of dd4d5b74, which are `private` to the view) on the same
///   documents read through this app's own readers, and compares what the screen would show with what the engine
///   answer would show. Every difference is printed as `P16DIFF|fixture|field|old|new`.
@MainActor
final class DailyOverviewDayContractTests: XCTestCase {
    private struct Fixture {
        let name: String
        let settingsInput: [String: Any]
        let settingsExpected: Any
        let input: [String: Any]
        let expected: [String: Any]
    }

    private func loadFixtures() throws -> [Fixture] {
        let bundle = Bundle(for: DailyOverviewDayContractTests.self)
        let url = bundle.url(forResource: "CrossPlatformContract", withExtension: "json")
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("CrossPlatformContract.json")
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let days = try XCTUnwrap(root["dailyOverviewDays"] as? [[String: Any]], "the contract has dailyOverviewDays")
        return try days.map { day in
            Fixture(
                name: day["name"] as? String ?? "?",
                settingsInput: try XCTUnwrap(day["settingsInput"] as? [String: Any]),
                settingsExpected: day["settingsExpected"] ?? NSNull(),
                input: try XCTUnwrap(day["input"] as? [String: Any]),
                expected: try XCTUnwrap(day["expected"] as? [String: Any])
            )
        }
    }

    private func canonicalJSON(_ value: Any) -> String {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "<not JSON>"
    }

    /// JSON with `null` members dropped: Swift optionals encode a missing value as an absent key, and the script reads
    /// `null` and absent the same (`??`).
    private func withoutNulls(_ value: Any) -> Any {
        if let map = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, item) in map where !(item is NSNull) { out[key] = withoutNulls(item) }
            return out
        }
        if let list = value as? [Any] { return list.map { withoutNulls($0) } }
        return value
    }

    private func jsonObject<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: [.fragmentsAllowed])
    }

    private func decode<T: Decodable>(_ type: T.Type, _ value: Any) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]))
    }

    // MARK: Steps 0–2 (the script and the Swift shapes)

    func testThereAreNineteenGoldenDays() throws {
        XCTAssertEqual(try loadFixtures().count, 19)
    }

    /// Step 0: `dailyOverviewSettings(settingsInput)` is `settingsExpected`, through the packed script and the wrapper.
    func testSettingsMatchEveryGoldenDay() throws {
        for fixture in try loadFixtures() {
            let raw = try XCTUnwrap(CanonicalBusinessEngine.callJSON("dailyOverviewSettings", arguments: [fixture.settingsInput]), fixture.name)
            XCTAssertEqual(canonicalJSON(raw), canonicalJSON(fixture.settingsExpected), "\(fixture.name): packed script")
            let input = CanonicalDailyOverviewSettingsInput(
                organizationId: fixture.settingsInput["organizationId"] as? String,
                liveOrganizationId: try XCTUnwrap(fixture.settingsInput["liveOrganizationId"] as? String),
                data: try XCTUnwrap(CanonicalJSONValue.from(fixture.settingsInput["data"])),
                dayKey: try XCTUnwrap(fixture.settingsInput["dayKey"] as? String),
                timeZone: try XCTUnwrap(fixture.settingsInput["timeZone"] as? String),
                now: try XCTUnwrap(fixture.settingsInput["now"] as? String)
            )
            let typed = try XCTUnwrap(CanonicalBusinessEngine.dailyOverviewSettings(input), "\(fixture.name): wrapper")
            XCTAssertEqual(
                canonicalJSON(withoutNulls(try jsonObject(typed))),
                canonicalJSON(withoutNulls(fixture.settingsExpected)),
                "\(fixture.name): wrapper"
            )
        }
    }

    /// Step 1: the fixture input passed straight to the packed script gives `expected`.
    func testPackedScriptGivesEveryGoldenDay() throws {
        for fixture in try loadFixtures() {
            let raw = try XCTUnwrap(CanonicalBusinessEngine.callJSON("dailyOverviewDay", arguments: [fixture.input]), fixture.name)
            XCTAssertEqual(canonicalJSON(raw), canonicalJSON(fixture.expected), fixture.name)
        }
    }

    /// Step 2: the input decoded into `CanonicalDailyOverviewDayInput` and sent through the wrapper gives `expected`
    /// (the Swift shapes lose nothing, in or out).
    func testSwiftShapesLoseNothing() throws {
        for fixture in try loadFixtures() {
            let input = try decode(CanonicalDailyOverviewDayInput.self, fixture.input)
            XCTAssertEqual(
                canonicalJSON(withoutNulls(try jsonObject(input))),
                canonicalJSON(withoutNulls(fixture.input)),
                "\(fixture.name): input round trip"
            )
            let day = try XCTUnwrap(CanonicalBusinessEngine.dailyOverviewDay(input), "\(fixture.name): wrapper")
            XCTAssertEqual(
                canonicalJSON(withoutNulls(try jsonObject(day))),
                canonicalJSON(withoutNulls(fixture.expected)),
                "\(fixture.name): wrapper output"
            )
        }
    }

    // MARK: Step 3 (the iPhone's current maths against the engine, before anything is deleted)

    func testOldSwiftScreenAgainstEngine() throws {
        let previousViewer = JobAccessContext.readViewer
        let previousSignedIn = JobAccessContext.signedIn
        defer {
            JobAccessContext.updateViewer(previousViewer)
            JobAccessContext.updateSignedIn(previousSignedIn)
            OrganizationBankHolidays.update([])
            OrganizationRulebookContext.update(from: nil)
        }
        var totalDiffs = 0
        var report: [String] = []
        for fixture in try loadFixtures() {
            let world = try LegacyWorld(fixture: fixture.input, settingsInput: fixture.settingsInput)
            world.install()
            let old = world.legacyScreen().fields()
            let day = try XCTUnwrap(
                CanonicalBusinessEngine.dailyOverviewDay(try decode(CanonicalDailyOverviewDayInput.self, fixture.input)),
                fixture.name
            )
            let new = EngineScreen(day: day).fields()
            var diffs = 0
            for key in Set(old.keys).union(new.keys).sorted() {
                let o = old[key] ?? "<absent>"
                let n = new[key] ?? "<absent>"
                guard o != n else { continue }
                diffs += 1
                let line = "P16DIFF|\(fixture.name)|\(key)|\(o)|\(n)"
                report.append(line)
                print(line)
            }
            let summary = "P16SUMMARY|\(fixture.name)|fields=\(Set(old.keys).union(new.keys).count)|diffs=\(diffs)|docs=\(world.readCounts)"
            report.append(summary)
            print(summary)
            totalDiffs += diffs
        }
        let reportPath = NSTemporaryDirectory() + "p16-daily-overview-comparison.txt"
        try? report.joined(separator: "\n").write(toFile: reportPath, atomically: true, encoding: .utf8)
        print("P16REPORT|\(reportPath)")
        XCTAssertEqual(totalDiffs, 0, "the iPhone's current Daily Overview and the engine differ (see P16DIFF lines)")
    }
}

// MARK: - The fixture's documents, read by this app's own readers

/// The golden day's documents as Firestore would hold them (ISO instants back to Timestamps), read through this app's
/// readers (`parseBookingDocuments` + `FirebaseBackend.booking(fromCanonical:)`, `parseManagerSiteBookingDocuments`,
/// `holidayBookings`, `parseAppUserDocument`, `operatives`, `jobs`, `subcontractors`, `subcontractorBookings`), and the
/// organisation built as `loadUserOrganization` builds it.
@MainActor
private struct LegacyWorld {
    let dayKey: String
    let organization: Organization
    let users: [AppUser]
    let operatives: [Operative]
    let bookings: [Booking]
    let managerBookings: [ManagerSiteBooking]
    let holidays: [HolidayBooking]
    let subBookings: [SubcontractorBooking]
    let subcontractors: [Subcontractor]
    let projects: [Project]
    let viewer: JobAccessViewer?
    let bankHolidayDayKeys: [String]
    let readCounts: String

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static func timestamp(_ value: Any?) -> Any? {
        guard let text = value as? String, let date = iso.date(from: text) ?? ISO8601DateFormatter().date(from: text) else { return value }
        return Timestamp(date: date)
    }

    /// `{ seconds, nanoseconds }` → Timestamp (the contract's instant shape).
    private static func firestoreData(_ value: Any) -> Any {
        if let map = value as? [String: Any] {
            if map.count == 2, let seconds = map["seconds"] as? NSNumber, let nanos = map["nanoseconds"] as? NSNumber {
                return Timestamp(seconds: seconds.int64Value, nanoseconds: nanos.int32Value)
            }
            return map.mapValues { firestoreData($0) }
        }
        if let list = value as? [Any] { return list.map { firestoreData($0) } }
        return value
    }

    private static func docs(_ rows: Any?, instantKeys: [String] = []) -> [(id: String, data: [String: Any])] {
        (rows as? [[String: Any]] ?? []).map { row in
            var data = row
            let id = data.removeValue(forKey: "id") as? String ?? ""
            for key in instantKeys where data[key] != nil { data[key] = timestamp(data[key]) }
            return (id, data)
        }
    }

    init(fixture input: [String: Any], settingsInput: [String: Any]) throws {
        dayKey = try XCTUnwrap(input["dayKey"] as? String)
        let orgData = try XCTUnwrap(Self.firestoreData(settingsInput["data"] ?? [:]) as? [String: Any])
        var org = Organization.make(
            fromFirestoreId: settingsInput["organizationId"] as? String ?? "ORG-GOLDEN",
            data: orgData,
            settings: FirebaseBackend.organizationSettingsFromOrgDocument(orgData)
        )
        FirebaseBackend.applyPayrollPolicyFields(from: orgData, to: &org)
        organization = org
        // The zone must be the organisation's before any day key below is read.
        OrganizationRulebookContext.update(from: org)

        // The roster fold's same-email ids (web `userIdAliases`, iOS `AppUser.sameEmailUserIds` on the kept person).
        let aliases = input["userIdAliases"] as? [String: String] ?? [:]
        users = Self.docs(input["users"]).map { doc in
            var user = FirebaseBackend.parseAppUserDocument(userId: doc.id, data: doc.data)
            let extra = aliases.filter { $0.value == doc.id }.map(\.key)
            if !extra.isEmpty { user.sameEmailUserIds = Array(Set(user.sameEmailUserIds + extra)).sorted() }
            return user
        }
        operatives = FirebaseBackend.operatives(fromDocuments: Self.docs(input["operatives"]))

        let bookingDocs = Self.docs(input["bookings"], instantKeys: ["date"])
        let bookingPayload: [[String: Any]] = bookingDocs.map {
            var data = $0.data
            if data["bookedBy"] == nil { data["bookedBy"] = "TEST-golden" }
            return ["id": $0.id, "data": FirebaseBackend.firestoreJSON(data)]
        }
        bookings = (CanonicalBusinessEngine.parseBookingDocuments(bookingPayload) ?? []).compactMap(FirebaseBackend.booking(fromCanonical:))

        let managerDocs = Self.docs(input["managerSiteBookings"], instantKeys: ["date"])
        let managerPayload: [[String: Any]] = managerDocs.map { ["id": $0.id, "data": FirebaseBackend.firestoreJSON($0.data)] }
        let overtimeRates = OvertimeBookingInputs.managerSiteRates(documents: managerPayload)
        // `FirebaseBackend.managerSiteBookingsFromFirestoreDocuments` (it takes snapshots, so its mapping is repeated here).
        managerBookings = (CanonicalBusinessEngine.parseManagerSiteBookingDocuments(managerPayload) ?? []).compactMap { row in
            guard let timeSlot = ManagerTimeSlot.fromStored(row.timeSlot),
                  let locationType = ManagerLocationType(rawValue: row.locationType) else { return nil }
            let locationKey = row.locationId?.trimmingCharacters(in: .whitespacesAndNewlines)
            var booking = ManagerSiteBooking(
                id: UUID(uuidString: row.id) ?? OperativeKeyRegistry.derivedUUID(for: "managerBooking.\(row.id)"),
                userId: row.userId,
                date: Date(timeIntervalSince1970: row.dateMs / 1000),
                timeSlot: timeSlot,
                locationType: locationType,
                locationId: (locationKey?.isEmpty == false ? locationKey : nil).map { WorkDocumentKeys.inAppId(for: $0) },
                customLocationName: row.customLocationName,
                workStartTime: row.workStartTime,
                workEndTime: row.workEndTime,
                isBreakRemoved: row.isBreakRemoved,
                bookingGroupId: row.bookingGroupId,
                createdAt: row.createdAtMs.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date(),
                updatedAt: row.updatedAtMs.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date()
            )
            booking.documentId = row.id == booking.id.uuidString ? nil : row.id
            booking.locationKey = locationKey?.isEmpty == false ? locationKey : nil
            booking.otMultiplierOverride = overtimeRates[row.id]
            return booking
        }

        holidays = FirebaseBackend.holidayBookings(
            fromDocuments: Self.docs(input["holidays"], instantKeys: ["startDate", "endDate"]),
            organizationId: org.firestoreDocumentId
        )
        // The fixture keeps only the fields Daily Overview reads; the stored document also has a type, which the reader
        // requires (`parseSubcontractorDocument`: nil without a name or a type).
        let firmDocs = Self.docs(input["subcontractors"]).map { doc -> (id: String, data: [String: Any]) in
            var data = doc.data
            if data["subcontractorType"] == nil { data["subcontractorType"] = "TEST-trade" }
            return (doc.id, data)
        }
        subcontractors = FirebaseBackend.subcontractors(fromDocuments: firmDocs, organizationId: org.firestoreDocumentId)
        let subDocs = Self.docs(input["subcontractorBookings"], instantKeys: ["date"]).map { doc -> (id: String, data: [String: Any]) in
            var data = doc.data
            if data["bookedBy"] == nil { data["bookedBy"] = "TEST-golden" }
            return (doc.id, data)
        }
        subBookings = FirebaseBackend.subcontractorBookings(fromDocuments: subDocs)

        let jobRows = input["jobs"] as? [[String: Any]] ?? []
        let projectDocs = Self.docs(jobRows.filter { ($0["collection"] as? String) != "smallWorks" }.map { $0.filter { $0.key != "collection" } })
        let smallDocs = Self.docs(jobRows.filter { ($0["collection"] as? String) == "smallWorks" }.map { $0.filter { $0.key != "collection" } })
        projects = FirebaseBackend.jobs(fromDocuments: projectDocs, smallWorks: false)
            + FirebaseBackend.jobs(fromDocuments: smallDocs, smallWorks: true)

        if let v = input["viewer"] as? [String: Any], let role = v["role"] as? [String: Any] {
            let toggles = v["toggles"] as? [String: Any] ?? [:]
            viewer = JobAccessViewer(
                role: .init(
                    isSuperAdmin: role["isSuperAdmin"] as? Bool ?? false,
                    isAdmin: role["isAdmin"] as? Bool ?? false,
                    isManager: role["isManager"] as? Bool ?? false,
                    isOperativeMode: role["isOperativeMode"] as? Bool ?? false
                ),
                projectsToggle: toggles["projects"] as? Bool ?? false,
                smallWorksToggle: toggles["smallWorks"] as? Bool ?? false,
                uid: v["uid"] as? String ?? "",
                ids: v["ids"] as? [String] ?? [],
                email: v["email"] as? String ?? ""
            )
        } else {
            viewer = nil
        }
        bankHolidayDayKeys = (input["settings"] as? [String: Any])?["bankHolidayDayKeys"] as? [String] ?? []
        func count(_ key: String) -> Int { (input[key] as? [Any])?.count ?? 0 }
        readCounts = [
            "bookings \(bookings.count)/\(count("bookings"))",
            "manager \(managerBookings.count)/\(count("managerSiteBookings"))",
            "leave \(holidays.count)/\(count("holidays"))",
            "users \(users.count)/\(count("users"))",
            "operatives \(operatives.count)/\(count("operatives"))",
            "subBookings \(subBookings.count)/\(count("subcontractorBookings"))",
            "subs \(subcontractors.count)/\(count("subcontractors"))",
            "jobs \(projects.count)/\(count("jobs"))",
        ].joined(separator: ",")
    }

    /// The globals the screen reads: zone and working hours (`OrganizationRulebookContext`), bank holidays, viewer.
    func install() {
        OrganizationRulebookContext.update(from: organization)
        OrganizationBankHolidays.update(bankHolidayDayKeys)
        JobAccessContext.updateSignedIn(viewer != nil)
        JobAccessContext.updateViewer(viewer)
    }

    func legacyScreen() -> LegacyDailyOverviewScreen {
        LegacyDailyOverviewScreen(
            overviewDate: OrganizationRulebookContext.date(fromDayKey: dayKey)!,
            organization: organization,
            users: users,
            operatives: operatives,
            bookings: bookings,
            managerBookings: managerBookings,
            holidays: holidays,
            subBookings: subBookings,
            subcontractors: subcontractors,
            projects: projects
        )
    }
}

// MARK: - What the screen shows, as comparable text

/// One person row as the screen draws it.
private struct ScreenRow {
    var name: String
    var bookedOperativeNames: [String]
    var subtitle: String
    var pill: String
    var chip: String
    var overtimeColour: Bool
}

private struct ScreenCard {
    var title: String
    var smallWorks: Bool
    var header: String
    var rows: [ScreenRow]
}

private struct ScreenGroup {
    var title: String
    var rows: [ScreenRow]
}

private struct ScreenModel {
    var dayLabel = ""
    var headlineHours = ""
    var headlinePeople = 0
    var unbookedCount = 0
    var unbookedNames: [String] = []
    var standardHours = ""
    var overtimeText = ""
    var jobsCount = 0
    var bookedCount = 0
    var officeCount = 0
    var wfhCount = 0
    var onSiteCount = 0
    var leaveCover: [String] = []
    var leaveIds: [String] = []
    var otherPeople = 0
    var otherGroups: [ScreenGroup] = []
    var siteSurvey: [ScreenRow] = []
    var cards: [ScreenCard] = []
    var empty = false

    func fields() -> [String: String] {
        var out: [String: String] = [
            "dayLabel": dayLabel,
            "glance.hours": headlineHours,
            "glance.people": "\(headlinePeople)",
            "glance.unbooked": "\(unbookedCount)",
            "glance.standardHours": standardHours,
            "glance.overtime": overtimeText,
            "glance.jobsActive": "\(jobsCount)",
            "glance.booked": "\(bookedCount)",
            "glance.office": "\(officeCount)",
            "glance.wfh": "\(wfhCount)",
            "glance.onSite": "\(onSiteCount)",
            "unbooked.names": unbookedNames.joined(separator: " ; "),
            "leaveCover.rows": leaveCover.joined(separator: " ; "),
            "leave.ids": leaveIds.joined(separator: ","),
            "other.people": "\(otherPeople)",
            "other.groups": otherGroups.map(\.title).joined(separator: ","),
            "siteSurvey.count": "\(siteSurvey.count)",
            "cards.order": cards.map(\.title).joined(separator: " | "),
            "empty": "\(empty)",
        ]
        func put(_ prefix: String, _ rows: [ScreenRow]) {
            out["\(prefix).count"] = "\(rows.count)"
            for (i, row) in rows.enumerated() {
                out["\(prefix).row[\(i)].name"] = row.name
                out["\(prefix).row[\(i)].bookedNames"] = row.bookedOperativeNames.joined(separator: ",")
                out["\(prefix).row[\(i)].subtitle"] = row.subtitle
                out["\(prefix).row[\(i)].pill"] = row.pill
                out["\(prefix).row[\(i)].chip"] = row.chip
                out["\(prefix).row[\(i)].otColour"] = "\(row.overtimeColour)"
            }
        }
        for group in otherGroups { put("other[\(group.title)]", group.rows) }
        put("siteSurvey", siteSurvey)
        for card in cards {
            out["card[\(card.title)].header"] = card.header
            out["card[\(card.title)].smallWorks"] = "\(card.smallWorks)"
            put("card[\(card.title)]", card.rows)
        }
        return out
    }
}

/// The engine's answer as the screen would draw it if it only showed the answer (numbers formatted with
/// `ScheduleCoverageFormat.hours`, the Type chip worded by `DailyOverviewTypeChip.label(forTone:)`).
private struct EngineScreen {
    let day: CanonicalDailyOverviewDay

    private func row(_ r: CanonicalDailyOverviewDay.PersonRow) -> ScreenRow {
        ScreenRow(
            name: r.name,
            bookedOperativeNames: r.kind == "subcontractor" ? r.bookedOperativeNames : [],
            subtitle: r.subtitle,
            pill: r.pillText,
            chip: DailyOverviewTypeChip.label(forTone: r.cell.tone),
            overtimeColour: (r.otClockHours ?? 0) > 0.05
        )
    }

    func fields() -> [String: String] {
        var m = ScreenModel()
        let fmt = ScheduleCoverageFormat.hours
        m.dayLabel = day.dayLabel
        m.headlineHours = "\(fmt(day.labourHours))h"
        m.headlinePeople = day.peopleCount
        m.unbookedCount = day.unbookedCount
        m.unbookedNames = day.unbookedNames
        m.standardHours = fmt(day.standardWorkedHours)
        m.overtimeText = day.overtimeText ?? (day.overtimeWorkedHours > 0.0001 ? "\(fmt(day.overtimeWorkedHours))h OT" : "0h OT")
        m.jobsCount = day.jobsCount
        m.bookedCount = day.bookedPeopleCount
        m.officeCount = day.officeCount
        m.wfhCount = day.wfhCount
        m.onSiteCount = day.onSiteCount
        m.leaveCover = day.leaveCoverRows.map { r in
            let ranges = r.missing.map { String(format: "%02d:%02d–%02d:%02d", $0.start / 60, $0.start % 60, $0.end / 60, $0.end % 60) }
            return "\(r.personName)|\(r.leaveLabel)|\(ranges.joined(separator: ", "))"
        }
        m.leaveIds = day.holidayIds
        m.otherGroups = day.otherGroups.map { ScreenGroup(title: $0.name, rows: $0.rows.map(row)) }
        m.otherPeople = Set(day.otherGroups.flatMap { $0.rows.compactMap(\.userId) }).count
        m.siteSurvey = day.siteSurveyRows.map(row)
        m.cards = day.jobCards.map { card in
            ScreenCard(
                title: "\(card.jobNumber) \(card.siteName)",
                smallWorks: card.isSmallWorks,
                header: "\(card.peopleCount) \(card.peopleCount == 1 ? "person" : "people") · \(card.bookedText)",
                rows: card.people.map(row)
            )
        }
        m.empty = day.empty
        return m.fields()
    }
}

// MARK: - The iPhone's Daily Overview maths as of dd4d5b74 (copied from DailyOverviewView.swift, where it is private)

@MainActor
private struct LegacyDailyOverviewScreen {
    let overviewDate: Date
    let organization: Organization
    let users: [AppUser]
    let operatives: [Operative]
    let bookings: [Booking]
    let managerBookings: [ManagerSiteBooking]
    let holidays: [HolidayBooking]
    let subBookings: [SubcontractorBooking]
    let subcontractors: [Subcontractor]
    let projects: [Project]

    private var payrollTimePolicy: OrgPayrollTimePolicy {
        PayrollTimePolicyCatalog.policy(for: overviewDate, organization: organization)
    }

    private var dayBookings: [Booking] {
        let scope = overviewScope
        return bookings.filter { booking in
            CanonicalBusinessEngine.businessCalendar.isDate(booking.date, inSameDayAs: overviewDate)
                && CanonicalBusinessEngine.bookingOccupiesDay(booking.status.rawValue) == true
                && labourBookingInScope(booking, scope: scope)
        }
    }

    private var dayHolidays: [HolidayBooking] { dayLeave ?? [] }

    private var dayLeave: [HolidayBooking]? {
        let scope = overviewScope
        let dayKey = OrganizationRulebookContext.dayKey(overviewDate)
        let candidates = holidays.filter { $0.startDayKey <= dayKey && $0.endDayKey >= dayKey }
        guard let ids = CanonicalBusinessEngine.dailyOverviewLeaveRecordIds(
            records: candidates.map {
                (id: $0.documentId, startDayKey: $0.startDayKey, endDayKey: $0.endDayKey, timeSlot: $0.timeSlot.rawValue, status: $0.status.rawValue)
            },
            dayKey: dayKey,
            timeZone: OrganizationRulebookContext.timeZoneIdentifier,
            bankHolidayDayKeys: OrganizationBankHolidays.dayKeys
        ) else { return nil }
        return candidates.filter { ids.contains($0.documentId) && holidayInScope($0, scope: scope) }
    }

    private var overviewScope: [String: Any]? {
        DailyOverviewScopeSupport.scope(users: users, operatives: operatives)
    }

    private func labourBookingInScope(_ booking: Booking, scope: [String: Any]?) -> Bool {
        guard scope != nil else { return true }
        let email = emailForLabourBooking(operativeId: booking.operativeId, operatives: operatives, users: users)
        return DailyOverviewScopeSupport.isRowInScope(scope, personIds: [booking.storedOperativeId], email: email)
    }

    private func managerBookingInScope(_ booking: ManagerSiteBooking, scope: [String: Any]?) -> Bool {
        guard scope != nil else { return true }
        let email = StaffEmailIdentity.account(forUserId: booking.userId, in: users)?.email
        return DailyOverviewScopeSupport.isRowInScope(scope, personIds: [booking.userId], email: email)
    }

    private func holidayInScope(_ holiday: HolidayBooking, scope: [String: Any]?) -> Bool {
        guard scope != nil else { return true }
        let ids = [holiday.userId, holiday.operativeIdRaw].compactMap { $0 }.filter { !$0.isEmpty }
        let email = holiday.userId.flatMap { StaffEmailIdentity.account(forUserId: $0, in: users)?.email }
            ?? holiday.operativeIdRaw.flatMap { raw in
                operatives.first { $0.documentId.caseInsensitiveCompare(raw) == .orderedSame }?.email
            }
        return DailyOverviewScopeSupport.isRowInScope(scope, personIds: ids, email: email)
    }

    private var scopedManagerBookings: [ManagerSiteBooking] {
        let scope = overviewScope
        guard scope != nil else { return managerBookings }
        return managerBookings.filter { managerBookingInScope($0, scope: scope) }
    }

    private var scopedSubcontractorBookings: [SubcontractorBooking] {
        DailyOverviewScopeSupport.isRowInScope(overviewScope, personIds: [], email: nil, subcontractor: true) ? subBookings : []
    }

    private func dayManager(_ type: ManagerLocationType) -> [ManagerSiteBooking] {
        let p = payrollTimePolicy
        return scopedManagerBookings
            .filter { CanonicalBusinessEngine.businessCalendar.isDate($0.date, inSameDayAs: overviewDate) && $0.locationType == type }
            .sorted { $0.minutesSortKey(policy: p) < $1.minutesSortKey(policy: p) }
    }

    private var dayOfficeBookings: [ManagerSiteBooking] { dayManager(.office) }
    private var dayWorkingFromHomeBookings: [ManagerSiteBooking] { dayManager(.workingFromHome) }
    private var daySiteSurveyBookings: [ManagerSiteBooking] { dayManager(.siteSurvey) }

    private var dayCustomBookingsByName: [String: [ManagerSiteBooking]] {
        let list = scopedManagerBookings.filter { booking in
            CanonicalBusinessEngine.businessCalendar.isDate(booking.date, inSameDayAs: overviewDate) && booking.locationType == .custom
        }
        return Dictionary(grouping: list) { booking in
            let name = booking.customLocationName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return name.isEmpty ? "Custom" : name
        }
    }

    private var onSitePeopleCount: Int {
        let cal = CanonicalBusinessEngine.businessCalendar
        var keys = Set<String>()
        for b in dayBookings { keys.insert(overviewPersonKey(operativeId: b.operativeId)) }
        for b in scopedManagerBookings {
            guard cal.isDate(b.date, inSameDayAs: overviewDate) else { continue }
            guard b.locationType == .project || b.locationType == .smallWork else { continue }
            keys.insert(overviewPersonKey(userId: b.userId))
        }
        for b in scopedSubcontractorBookings where cal.isDate(b.date, inSameDayAs: overviewDate) && b.status.occupiesDay {
            keys.insert("sub:\(b.subcontractorId.uuidString)")
        }
        return keys.count
    }

    private var officePeopleCount: Int { Set(dayOfficeBookings.map { overviewPersonKey(userId: $0.userId) }).count }
    private var wfhPeopleCount: Int { Set(dayWorkingFromHomeBookings.map { overviewPersonKey(userId: $0.userId) }).count }

    private var unbookedLabourRows: [CanonicalUnbookedLabourRow] {
        let detection = organization.settings.warningDetection
        return WarningsComputation.unbookedLabourRowsOnDay(
            day: overviewDate,
            users: users,
            operatives: operatives,
            operativeBookings: bookings,
            managerBookings: managerBookings,
            holidays: holidays,
            policy: payrollTimePolicy,
            includeWeekends: detection.includeWeekendsForUnbookedLabour,
            excludedUserIds: detection.excludedUserIdsFromUnbookedWarnings,
            weekendCoverage: detection.weekendCoverage,
            scope: .dailyOverview
        )
    }

    private var unbookedAllNames: [String] {
        unbookedLabourRows.map { "\($0.operativeName) (missing \(ScheduleCoverageFormat.hours($0.missingHours))h)" }
    }

    private var bookedPeopleCount: Int {
        let cal = CanonicalBusinessEngine.businessCalendar
        var keys = Set<String>()
        for b in dayBookings { keys.insert(overviewPersonKey(operativeId: b.operativeId)) }
        for b in scopedManagerBookings where cal.isDate(b.date, inSameDayAs: overviewDate) { keys.insert(overviewPersonKey(userId: b.userId)) }
        for b in scopedSubcontractorBookings where cal.isDate(b.date, inSameDayAs: overviewDate) && b.status.occupiesDay {
            keys.insert("sub:\(b.subcontractorId.uuidString)")
        }
        return keys.count
    }

    private var dayJobSiteHourSplits: [CanonicalWorkedHoursSplit] {
        let p = payrollTimePolicy
        let cal = CanonicalBusinessEngine.businessCalendar
        var splits: [CanonicalWorkedHoursSplit] = []
        for b in dayBookings { if let split = b.workedHoursSplit(policy: p) { splits.append(split) } }
        for b in scopedManagerBookings {
            guard cal.isDate(b.date, inSameDayAs: overviewDate) else { continue }
            guard b.locationType == .project || b.locationType == .smallWork else { continue }
            if let split = b.workedHoursSplit(policy: p) { splits.append(split) }
        }
        for b in scopedSubcontractorBookings where cal.isDate(b.date, inSameDayAs: overviewDate) && b.status.occupiesDay {
            if let split = b.payrollMirrorBooking().workedHoursSplit(policy: p) { splits.append(split) }
        }
        return splits
    }

    private var dayJobSitePayResults: [PayrollHoursResult] {
        let p = payrollTimePolicy
        let cal = CanonicalBusinessEngine.businessCalendar
        var results = dayBookings.map { $0.payrollHoursResult(policy: p) }
        for b in scopedManagerBookings
        where cal.isDate(b.date, inSameDayAs: overviewDate) && (b.locationType == .project || b.locationType == .smallWork) {
            results.append(b.payrollHoursResult(policy: p))
        }
        for b in scopedSubcontractorBookings where cal.isDate(b.date, inSameDayAs: overviewDate) && b.status.occupiesDay {
            results.append(b.payrollMirrorBooking().payrollHoursResult(policy: p))
        }
        return results
    }

    private var dayJobSiteLabourHours: Double { dayJobSitePayResults.reduce(0) { $0 + $1.totalPaidHours } }

    private var dayJobSiteOvertimeText: String {
        var clock = 0.0
        var breakHours = 0.0
        var multipliers = Set<Double>()
        for result in dayJobSitePayResults {
            let multiplied = result.multipliedHours
            clock += multiplied?.clockHours ?? result.outsideHours
            breakHours += multiplied?.breakHours ?? 0
            if result.outsideHours > 0 { multipliers.insert(result.outsideMultiplier) }
        }
        guard clock > 0.0001 else { return "0h OT" }
        guard multipliers.count <= 1 else { return "\(ScheduleCoverageFormat.hours(clock))h OT" }
        return CanonicalBusinessEngine.overtimeTotalText(
            clockHours: clock, multiplier: dayJobSiteOvertimeMultiplier, breakHours: breakHours
        ) ?? "\(ScheduleCoverageFormat.hours(clock))h OT"
    }

    private var dayJobSiteStandardPortionHours: Double { dayJobSitePayResults.reduce(0) { $0 + $1.standardHours } }

    private var dayJobSiteOvertimeMultiplier: Double {
        let fromBookings = dayJobSiteHourSplits.filter { $0.outsideHours > 0 }.reduce(0) { max($0, $1.outsideMultiplier) }
        if fromBookings > 0 { return fromBookings }
        return PayrollTimePolicyCatalog.timelinePolicy(for: overviewDate, policy: payrollTimePolicy).outsideMultiplier
    }

    private func overviewPersonKey(operativeId: UUID) -> String {
        let email = emailForLabourBooking(operativeId: operativeId, operatives: operatives, users: users)
        return StaffEmailIdentity.personKey(email: email, fallbackId: "op:\(operativeId.uuidString)")
    }

    private func overviewPersonKey(userId: String) -> String {
        let email = StaffEmailIdentity.account(forUserId: userId, in: users)?.email
        return StaffEmailIdentity.personKey(email: email, fallbackId: "u:\(userId)")
    }

    private var bookingsByProject: [UUID: [Booking]] { Dictionary(grouping: dayBookings) { $0.projectId } }

    private var displayedProjectIds: [UUID] {
        var ids = Set(bookingsByProject.keys)
        let managerIds = scopedManagerBookings.compactMap { booking -> UUID? in
            guard CanonicalBusinessEngine.businessCalendar.isDate(booking.date, inSameDayAs: overviewDate),
                  booking.locationType == .project || booking.locationType == .smallWork else { return nil }
            return booking.locationId
        }
        let subcontractorIds = scopedSubcontractorBookings.compactMap { booking -> UUID? in
            guard CanonicalBusinessEngine.businessCalendar.isDate(booking.date, inSameDayAs: overviewDate),
                  booking.status.occupiesDay else { return nil }
            return booking.projectId
        }
        ids.formUnion(managerIds)
        ids.formUnion(subcontractorIds)
        return Array(ids)
    }

    private var leaveCoverRows: [Warning] {
        WarningsComputation.leaveCoverRowsOnDay(
            day: overviewDate,
            users: users,
            operatives: operatives,
            operativeBookings: bookings,
            managerBookings: managerBookings,
            holidays: holidays,
            policy: payrollTimePolicy,
            warningDetection: organization.settings.warningDetection,
            scope: .dailyOverview
        )
    }

    private func managerName(for userId: String) -> String { dailyOverviewManagerName(userId: userId, users: users) }

    /// `managerBookingRevampRow` (Other / Site survey).
    private func managerRow(_ booking: ManagerSiteBooking) -> ScreenRow {
        let coverage = booking.scheduleCoverageSubtitle(policy: payrollTimePolicy)
        let chip = DailyOverviewTypeChip.kind(for: booking.payrollHoursResult(policy: payrollTimePolicy), timeSlot: booking.timeSlot.rawValue)
        return ScreenRow(
            name: managerName(for: booking.userId),
            bookedOperativeNames: [],
            subtitle: ProjectBookingCard.timesOnlySubtitle(booking.operativePayrollProbe(), fallback: coverage.text),
            pill: booking.scheduleCoveragePillHours(policy: payrollTimePolicy),
            chip: chip?.label ?? "",
            overtimeColour: coverage.emphasizedOvertime
        )
    }

    func fields() -> [String: String] {
        var m = ScreenModel()
        let formatter = DateFormatter()
        formatter.dateFormat = "EEEE, d MMMM yyyy"
        formatter.timeZone = CanonicalBusinessEngine.businessCalendar.timeZone
        m.dayLabel = formatter.string(from: overviewDate)
        let unbooked = unbookedAllNames
        m.headlineHours = "\(ScheduleCoverageFormat.hours(dayJobSiteLabourHours))h"
        m.headlinePeople = max(onSitePeopleCount, bookedPeopleCount)
        m.unbookedCount = unbooked.count
        m.unbookedNames = unbooked
        m.standardHours = ScheduleCoverageFormat.hours(dayJobSiteStandardPortionHours)
        m.overtimeText = dayJobSiteOvertimeText
        m.jobsCount = displayedProjectIds.count
        m.bookedCount = bookedPeopleCount
        m.officeCount = officePeopleCount
        m.wfhCount = wfhPeopleCount
        m.onSiteCount = onSitePeopleCount
        m.leaveCover = leaveCoverRows.map { w in
            let d = w.annualLeave
            return "\(d?.personName ?? "")|\(d?.leaveLabel ?? "")|\((d?.missingRanges ?? []).joined(separator: ", "))"
        }
        m.leaveIds = dayLeave.map { $0.map(\.documentId) } ?? ["<could not be worked out>"]
        let office = dayOfficeBookings
        let wfh = dayWorkingFromHomeBookings
        let custom = dayCustomBookingsByName
        m.otherPeople = Set(office.map(\.userId)).union(wfh.map(\.userId)).union(custom.values.flatMap { $0 }.map(\.userId)).count
        if !office.isEmpty { m.otherGroups.append(ScreenGroup(title: "Office", rows: office.map(managerRow))) }
        if !wfh.isEmpty { m.otherGroups.append(ScreenGroup(title: "Working from home", rows: wfh.map(managerRow))) }
        for name in custom.keys.sorted() {
            m.otherGroups.append(ScreenGroup(title: name, rows: (custom[name] ?? []).map(managerRow)))
        }
        m.siteSurvey = daySiteSurveyBookings.map(managerRow)
        // `liveProjectsRevampSection`: a card only for a job this phone has; ordered by site name.
        let ids = displayedProjectIds.sorted { id1, id2 in
            guard let p1 = projects.first(where: { $0.id == id1 }), let p2 = projects.first(where: { $0.id == id2 }) else { return false }
            return p1.siteName < p2.siteName
        }
        let byProject = bookingsByProject
        for id in ids {
            guard let project = projects.first(where: { $0.id == id }) else { continue }
            m.cards.append(LegacyProjectBookingCard(
                project: project,
                bookings: byProject[id] ?? [],
                day: overviewDate,
                scope: overviewScope,
                policy: payrollTimePolicy,
                users: users,
                operatives: operatives,
                managerBookings: managerBookings,
                subBookings: subBookings,
                subcontractors: subcontractors
            ).screen())
        }
        m.empty = displayedProjectIds.isEmpty && dayHolidays.isEmpty && office.isEmpty && wfh.isEmpty && custom.isEmpty
            && daySiteSurveyBookings.isEmpty
        return m.fields()
    }
}

/// `ProjectBookingCard` as of dd4d5b74 (sorting, counts, hours, booked text and person rows).
@MainActor
private struct LegacyProjectBookingCard {
    let project: Project
    let bookings: [Booking]
    let day: Date
    let scope: [String: Any]?
    let policy: OrgPayrollTimePolicy
    let users: [AppUser]
    let operatives: [Operative]
    let managerBookings: [ManagerSiteBooking]
    let subBookings: [SubcontractorBooking]
    let subcontractors: [Subcontractor]

    private func timeSlotOrder(_ timeSlot: TimeSlot) -> Int {
        switch timeSlot {
        case .morning: return 1
        case .afternoon: return 2
        case .fullDay: return 3
        case .customHours: return 3
        case .evening: return 4
        case .overtime: return 5
        }
    }

    private var sortedBookings: [Booking] {
        bookings.sorted { booking1, booking2 in
            let order1 = timeSlotOrder(booking1.timeSlot)
            let order2 = timeSlotOrder(booking2.timeSlot)
            if order1 != order2 { return order1 < order2 }
            let k1 = booking1.minutesSortKey(policy: policy)
            let k2 = booking2.minutesSortKey(policy: policy)
            if k1 != k2 { return k1 < k2 }
            if let operative1 = operatives.first(where: { $0.id == booking1.operativeId }),
               let operative2 = operatives.first(where: { $0.id == booking2.operativeId }) {
                return operative1.name < operative2.name
            }
            return false
        }
    }

    private var managerBookingsThisProjectDay: [ManagerSiteBooking] {
        managerBookings
            .filter { booking in
                booking.locationId == project.id &&
                    (booking.locationType == .project || booking.locationType == .smallWork) &&
                    CanonicalBusinessEngine.businessCalendar.isDate(booking.date, inSameDayAs: day) &&
                    (scope == nil || DailyOverviewScopeSupport.isRowInScope(
                        scope,
                        personIds: [booking.userId],
                        email: StaffEmailIdentity.account(forUserId: booking.userId, in: users)?.email
                    ))
            }
            .sorted { $0.minutesSortKey(policy: policy) < $1.minutesSortKey(policy: policy) }
    }

    private var subcontractorBookingsThisProjectDay: [SubcontractorBooking] {
        guard DailyOverviewScopeSupport.isRowInScope(scope, personIds: [], email: nil, subcontractor: true) else { return [] }
        return subBookings
            .filter { booking in
                booking.projectId == project.id &&
                    CanonicalBusinessEngine.businessCalendar.isDate(booking.date, inSameDayAs: day) &&
                    booking.status.occupiesDay
            }
            .sorted { $0.payrollMirrorBooking().minutesSortKey(policy: policy) < $1.payrollMirrorBooking().minutesSortKey(policy: policy) }
    }

    private var cardPeopleCount: Int {
        var keys = Set<String>()
        for booking in sortedBookings {
            let email = emailForLabourBooking(operativeId: booking.operativeId, operatives: operatives, users: users)
            keys.insert(StaffEmailIdentity.personKey(email: email, fallbackId: "op:\(booking.operativeId.uuidString)"))
        }
        for booking in managerBookingsThisProjectDay {
            let email = StaffEmailIdentity.account(forUserId: booking.userId, in: users)?.email
            keys.insert(StaffEmailIdentity.personKey(email: email, fallbackId: "u:\(booking.userId)"))
        }
        for booking in subcontractorBookingsThisProjectDay { keys.insert("sub:\(booking.subcontractorId.uuidString)") }
        return keys.count
    }

    private var results: [PayrollHoursResult] {
        var results = sortedBookings.map { $0.payrollHoursResult(policy: policy) }
        results += managerBookingsThisProjectDay.map { $0.payrollHoursResult(policy: policy) }
        results += subcontractorBookingsThisProjectDay.map { $0.payrollMirrorBooking().payrollHoursResult(policy: policy) }
        return results
    }

    private var cardBookedText: String {
        var booked = sortedBookings.reduce(0.0) { $0 + $1.paidBookedHours(policy: policy) }
        booked += managerBookingsThisProjectDay.reduce(0.0) { $0 + $1.paidBookedHours(policy: policy) }
        booked += subcontractorBookingsThisProjectDay.reduce(0.0) { $0 + $1.payrollMirrorBooking().paidBookedHours(policy: policy) }
        let all = results
        let clock = all.reduce(0.0) { $0 + ($1.multipliedHours?.clockHours ?? 0) }
        let overtime = clock > 0.05 ? clock : 0
        let rates = Set(all.filter { $0.outsideHours > 0 }.map(\.outsideMultiplier))
        return CanonicalBusinessEngine.bookedWithOvertimeText(
            bookedHours: booked, clockHours: overtime, multiplier: rates.count == 1 ? rates.first : nil
        ) ?? "\(ScheduleCoverageFormat.hours(booked))h booked"
    }

    private func pill(_ result: PayrollHoursResult) -> String { ScheduleCoverageFormat.hours(result.totalPaidHours) + "h" }

    func screen() -> ScreenCard {
        let p = policy
        var keyed: [(Int, String, ScreenRow)] = []
        for b in sortedBookings {
            let personName = rosterNameForLabourBooking(operativeId: b.operativeId, operatives: operatives, users: users)
            let sub = b.scheduleCoverageSubtitle(policy: p)
            let chip = DailyOverviewTypeChip.kind(for: b.payrollHoursResult(policy: p), timeSlot: b.timeSlot.rawValue)
            keyed.append((b.minutesSortKey(policy: p), personName, ScreenRow(
                name: personName,
                bookedOperativeNames: [],
                subtitle: ProjectBookingCard.timesOnlySubtitle(b, fallback: sub.text),
                pill: pill(b.payrollHoursResult(policy: p)),
                chip: chip?.label ?? "",
                overtimeColour: sub.emphasizedOvertime
            )))
        }
        for b in managerBookingsThisProjectDay {
            let sub = b.scheduleCoverageSubtitle(policy: p)
            let name = dailyOverviewManagerName(userId: b.userId, users: users)
            let chip = DailyOverviewTypeChip.kind(for: b.payrollHoursResult(policy: p), timeSlot: b.timeSlot.rawValue)
            keyed.append((b.minutesSortKey(policy: p), name, ScreenRow(
                name: name,
                bookedOperativeNames: [],
                subtitle: ProjectBookingCard.timesOnlySubtitle(b.operativePayrollProbe(), fallback: sub.text),
                pill: pill(b.payrollHoursResult(policy: p)),
                chip: chip?.label ?? "",
                overtimeColour: sub.emphasizedOvertime
            )))
        }
        for b in subcontractorBookingsThisProjectDay {
            let mirror = b.payrollMirrorBooking()
            let sub = mirror.scheduleCoverageSubtitle(policy: p)
            let firm = subcontractors.first(where: { $0.id == b.subcontractorId })
            let baseName = firm?.name ?? "Subcontractor"
            let chip = DailyOverviewTypeChip.kind(for: mirror.payrollHoursResult(policy: p), timeSlot: mirror.timeSlot.rawValue)
            keyed.append((mirror.minutesSortKey(policy: p), baseName, ScreenRow(
                name: baseName,
                bookedOperativeNames: b.bookedOperativeNames(subcontractor: firm),
                subtitle: ProjectBookingCard.timesOnlySubtitle(mirror, fallback: sub.text),
                pill: pill(mirror.payrollHoursResult(policy: p)),
                chip: chip?.label ?? "",
                overtimeColour: sub.emphasizedOvertime
            )))
        }
        let rows = keyed.sorted {
            if $0.0 != $1.0 { return $0.0 < $1.0 }
            return $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending
        }.map(\.2)
        let count = cardPeopleCount
        return ScreenCard(
            title: "\(project.jobNumber) \(project.siteName)",
            smallWorks: project.isSmallWorksDocument,
            header: "\(count) \(count == 1 ? "person" : "people") · \(cardBookedText)",
            rows: rows
        )
    }
}
