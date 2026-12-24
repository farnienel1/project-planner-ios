import XCTest
import FirebaseFirestore
@testable import Project_Planner

/// RULEBOOK 1.118.0–1.121.3 §6 (web P16 / P18): Daily Overview's whole day is the rulebook's `dailyOverviewDay`, with the
/// day's settings from `dailyOverviewSettings`. The golden days are `CrossPlatformContract.json` `dailyOverviewDays`,
/// `dailyOverviewReaderRowDays` and `ruleCalls` (mirrored from web by `scripts/sync-rulebook-from-web.sh`).
///
/// Web hand-off `docs/ios-handoff/p16-daily-overview.md`, step 3:
/// 0. `dailyOverviewSettings(settingsInput)` is `settingsExpected`;
/// 1. the fixture input passed straight to the packed script gives `expected`;
/// 2. the Swift `Codable` shapes lose nothing, in or out;
/// 3. the app's own input builder (`DailyOverviewInput`), fed the documents as this app's readers read them, gives
///    `expected` — what Daily Overview now shows.
@MainActor
final class DailyOverviewDayContractTests: XCTestCase {
    /// Shared static state leaks between test classes; every test here starts and ends with no viewer, no bank holidays
    /// and no open organisation.
    nonisolated override func setUp() {
        super.setUp()
        MainActor.assumeIsolated { Self.resetShared() }
    }

    nonisolated override func tearDown() {
        MainActor.assumeIsolated { Self.resetShared() }
        super.tearDown()
    }

    private static func resetShared() {
        JobAccessContext.updateViewer(nil)
        JobAccessContext.updateSignedIn(false)
        OrganizationBankHolidays.update([])
        OrganizationRulebookContext.update(from: nil)
    }

    fileprivate struct Fixture {
        let name: String
        let settingsInput: [String: Any]
        let settingsExpected: Any
        let input: [String: Any]
        let expected: [String: Any]
    }

    private func contract() throws -> [String: Any] {
        let bundle = Bundle(for: DailyOverviewDayContractTests.self)
        let url = bundle.url(forResource: "CrossPlatformContract", withExtension: "json")
            ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("CrossPlatformContract.json")
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func loadFixtures() throws -> [Fixture] {
        let days = try XCTUnwrap(try contract()["dailyOverviewDays"] as? [[String: Any]], "the contract has dailyOverviewDays")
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

    fileprivate static func canonicalJSON(_ value: Any) -> String {
        let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys])
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "<not JSON>"
    }

    private func canonicalJSON(_ value: Any) -> String { Self.canonicalJSON(value) }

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

    /// Lists that only name fields ("these are times"): their order means nothing, and it follows the order of the input's
    /// keys, which a Swift dictionary does not keep. Compared by content, repeats included; every other list in order.
    private static let fieldNameLists = ["timestampFields", "serverTimestampFields", "serverTimeFields"]

    /// The first place two JSON values differ ("jobCards[0].people[1].subtitle: a ≠ b"), for a readable failure.
    private func firstDifference(_ a: Any, _ b: Any, path: String = "") -> String? {
        if let x = a as? [String: Any], let y = b as? [String: Any] {
            for key in Set(x.keys).union(y.keys).sorted() {
                guard let left = x[key] else { return "\(path).\(key): <absent> ≠ \(canonicalJSON(y[key]!))" }
                guard let right = y[key] else { return "\(path).\(key): \(canonicalJSON(left)) ≠ <absent>" }
                if let found = firstDifference(left, right, path: "\(path).\(key)") { return found }
            }
            return nil
        }
        if let x = a as? [Any], let y = b as? [Any] {
            guard x.count == y.count else { return "\(path): \(x.count) items ≠ \(y.count) items" }
            if Self.fieldNameLists.contains(where: { path.hasSuffix(".\($0)") }),
               let left = x as? [String], let right = y as? [String] {
                let (l, r) = (left.sorted(), right.sorted())
                return l == r ? nil : "\(path): \(l) ≠ \(r)"
            }
            for (index, pair) in zip(x, y).enumerated() {
                if let found = firstDifference(pair.0, pair.1, path: "\(path)[\(index)]") { return found }
            }
            return nil
        }
        let left = canonicalJSON(a)
        let right = canonicalJSON(b)
        return left == right ? nil : "\(path): \(left) ≠ \(right)"
    }

    /// A row echoes its booking's stored `customLocationName`. This app's manager-booking reader keeps no blank name
    /// ("  " is read as none), so a blank one is not echoed; the screen never shows the echo (the group is "Custom" on
    /// both). Only that blank echo is dropped before comparing; every name that is shown still has to match.
    private func withoutBlankEchoedPlaceNames(_ value: Any) -> Any {
        if let map = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, item) in map {
                if key == "customLocationName", let text = item as? String,
                   text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                out[key] = withoutBlankEchoedPlaceNames(item)
            }
            return out
        }
        if let list = value as? [Any] { return list.map { withoutBlankEchoedPlaceNames($0) } }
        return value
    }

    private func jsonObject<T: Encodable>(_ value: T) throws -> Any {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: [.fragmentsAllowed])
    }

    private func decode<T: Decodable>(_ type: T.Type, _ value: Any) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]))
    }

    // MARK: Steps 0–2 (the script and the Swift shapes)

    func testEveryGoldenDayIsHere() throws {
        // 19 days (1.118.1) and the twentieth, one person under ids in another letter case (1.120.0).
        XCTAssertGreaterThanOrEqual(try loadFixtures().count, 20)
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
            XCTAssertNil(firstDifference(raw, fixture.expected), fixture.name)
        }
    }

    /// Step 2: the input decoded into `CanonicalDailyOverviewDayInput` and sent through the wrapper gives `expected`
    /// (the Swift shapes lose nothing, in or out).
    func testSwiftShapesLoseNothing() throws {
        for fixture in try loadFixtures() {
            let input = try decode(CanonicalDailyOverviewDayInput.self, fixture.input)
            XCTAssertNil(
                firstDifference(withoutNulls(try jsonObject(input)), withoutNulls(fixture.input)),
                "\(fixture.name): input round trip"
            )
            let day = try XCTUnwrap(CanonicalBusinessEngine.dailyOverviewDay(input), "\(fixture.name): wrapper")
            XCTAssertNil(
                firstDifference(withoutNulls(try jsonObject(day)), withoutNulls(fixture.expected)),
                "\(fixture.name): wrapper output"
            )
        }
    }

    /// RULEBOOK 1.121.0 §6: reader rows (`dateMs`, no `date`) give the same day as the ISO rows of the case named
    /// `sameAs`, through the Swift shapes too.
    func testReaderRowDaysMatchTheirIsoDays() throws {
        let cases = try XCTUnwrap(try contract()["dailyOverviewReaderRowDays"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)
        let byName = Dictionary(try loadFixtures().map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in cases {
            let name = entry["name"] as? String ?? "?"
            let sameAs = try XCTUnwrap(byName[try XCTUnwrap(entry["sameAs"] as? String)], name)
            let input = try XCTUnwrap(entry["input"] as? [String: Any], name)
            let raw = try XCTUnwrap(CanonicalBusinessEngine.callJSON("dailyOverviewDay", arguments: [input]), name)
            XCTAssertNil(firstDifference(raw, sameAs.expected), "\(name): packed script")
            let typed = try XCTUnwrap(CanonicalBusinessEngine.dailyOverviewDay(try decode(CanonicalDailyOverviewDayInput.self, input)), name)
            XCTAssertNil(firstDifference(withoutNulls(try jsonObject(typed)), withoutNulls(sameAs.expected)), "\(name): wrapper")
        }
    }

    /// RULEBOOK 1.120.1 / 1.121.3: every `ruleCalls` case (`dailyOverviewRowSubtitle`, `formatOverviewHours`,
    /// `homeHeaderDayLabel`, a `dailyOverviewDay` leave-rows day, and the bank-holiday unbooked rules) through the
    /// packed script: `args` when present, else `[input]`.
    func testEveryRuleCallGivesItsExpectedAnswer() throws {
        let calls = try XCTUnwrap(try contract()["ruleCalls"] as? [[String: Any]])
        XCTAssertFalse(calls.isEmpty)
        for call in calls {
            let function = try XCTUnwrap(call["function"] as? String)
            let name = "\(function): \(call["name"] as? String ?? "?")"
            let arguments = call["args"] as? [Any] ?? [call["input"] ?? NSNull()]
            let raw = try XCTUnwrap(CanonicalBusinessEngine.callJSON(function, arguments: arguments), name)
            XCTAssertNil(firstDifference(raw, call["expected"] ?? NSNull()), name)
        }
    }

    /// The typed wrappers the screens call answer as the contract does.
    func testHoursAndHomeDateWrappersMatchTheContract() throws {
        let calls = try XCTUnwrap(try contract()["ruleCalls"] as? [[String: Any]])
        var hours = 0
        var dates = 0
        for call in calls {
            switch call["function"] as? String {
            case "formatOverviewHours":
                let value = try XCTUnwrap((call["input"] as? NSNumber)?.doubleValue)
                XCTAssertEqual(CanonicalBusinessEngine.formatOverviewHours(value), call["expected"] as? String, "\(value)")
                hours += 1
            case "homeHeaderDayLabel":
                let args = try XCTUnwrap(call["args"] as? [Any])
                let atMs = try XCTUnwrap((args[0] as? NSNumber)?.doubleValue)
                let zone = try XCTUnwrap(args[1] as? String)
                XCTAssertEqual(
                    CanonicalBusinessEngine.homeHeaderDayLabel(atMs: atMs, timeZone: zone),
                    call["expected"] as? String,
                    "\(atMs) \(zone)"
                )
                dates += 1
            default:
                continue
            }
        }
        XCTAssertGreaterThan(hours, 0)
        XCTAssertGreaterThan(dates, 0)
    }

    /// P18 (A3, §23): Home's date line is the organisation's day, not the phone's — a late-evening UTC instant is the
    /// next day in Sydney and the same day in London.
    func testHomeDateIsTheOrganisationDay() {
        // 2026-12-08T23:30:00Z
        let atMs = 1_796_772_600_000.0
        XCTAssertEqual(CanonicalBusinessEngine.homeHeaderDayLabel(atMs: atMs, timeZone: "Europe/London"), "Tuesday 8 Dec")
        XCTAssertEqual(CanonicalBusinessEngine.homeHeaderDayLabel(atMs: atMs, timeZone: "Australia/Sydney"), "Wednesday 9 Dec")
        XCTAssertEqual(
            HomeDateLine.text(at: Date(timeIntervalSince1970: atMs / 1000), timeZone: "Australia/Sydney"),
            "Wednesday 9 Dec"
        )
    }

    // MARK: Step 3 (the app's own input builder)

    /// The documents as this app's readers read them, through `DailyOverviewInput` (the screen's builder), give the
    /// golden day for every case. The ids, zone and settings the screen passes are the ones checked here.
    func testTheAppsInputBuilderGivesEveryGoldenDay() throws {
        var failures: [String] = []
        for fixture in try loadFixtures() {
            let world = try GoldenDayWorld(fixture: fixture.input, settingsInput: fixture.settingsInput)
            world.install()
            let input = world.screenInput()
            let day = try XCTUnwrap(CanonicalBusinessEngine.dailyOverviewDay(input), fixture.name)
            let shown = withoutBlankEchoedPlaceNames(withoutNulls(try jsonObject(day)))
            let golden = withoutBlankEchoedPlaceNames(withoutNulls(fixture.expected))
            if let difference = firstDifference(shown, golden) {
                failures.append("\(fixture.name) [\(world.readCounts)]: \(difference)")
            }
            Self.resetShared()
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    /// The app's settings builder (`DailyOverviewInput.settings`) over the organisation as `loadUserOrganization`
    /// builds it reads the same settings as `dailyOverviewSettings` over the stored document.
    func testTheAppsSettingsBuilderReadsTheStoredDocument() throws {
        for fixture in try loadFixtures() {
            let world = try GoldenDayWorld(fixture: fixture.input, settingsInput: fixture.settingsInput)
            world.install()
            let built = world.screenSettings()
            let expected = try XCTUnwrap(fixture.settingsExpected as? [String: Any], fixture.name)
            var builtJSON = try XCTUnwrap(withoutNulls(try jsonObject(built)) as? [String: Any])
            builtJSON.removeValue(forKey: "bankHolidayDayKeys")
            XCTAssertNil(firstDifference(builtJSON, withoutNulls(expected)), fixture.name)
            Self.resetShared()
        }
    }
}

// MARK: - The fixture's documents, read by this app's own readers

/// The golden day's documents as Firestore would hold them (ISO instants back to Timestamps), read through this app's
/// readers (`parseBookingDocuments` + `FirebaseBackend.booking(fromCanonical:)`, `parseManagerSiteBookingDocuments`,
/// `holidayBookings`, `parseAppUserDocument`, `operatives`, `jobs`, `subcontractors`, `subcontractorBookings`), and the
/// organisation built as `loadUserOrganization` builds it.
@MainActor
private struct GoldenDayWorld {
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
    let now: Date
    let userIdAliases: [String: String]
    let enforcedReads: Bool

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
        now = try XCTUnwrap(Self.iso.date(from: try XCTUnwrap(input["now"] as? String)))
        userIdAliases = aliases
        enforcedReads = input["enforcedReads"] as? Bool ?? false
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


    /// What the screen sends: `DailyOverviewInput.make` over the read documents, the viewer and the settings builder.
    func screenSettings() -> CanonicalDailyOverviewDayInput.Settings {
        DailyOverviewInput.settings(
            organization: organization,
            dayKey: dayKey,
            now: now,
            timeZone: OrganizationRulebookContext.timeZoneIdentifier,
            payrollPolicyDocument: PayrollTimePolicyCatalog.payrollPolicyDocument(for: organization),
            bankHolidayDayKeys: bankHolidayDayKeys
        )
    }

    func screenInput() -> CanonicalDailyOverviewDayInput {
        DailyOverviewInput.make(
            dayKey: dayKey,
            now: now,
            timeZone: OrganizationRulebookContext.timeZoneIdentifier,
            documents: .init(
                jobs: projects,
                bookings: bookings,
                managerBookings: managerBookings,
                holidays: holidays,
                users: users,
                userIdAliases: userIdAliases,
                operatives: operatives,
                subcontractorBookings: subBookings,
                subcontractors: subcontractors
            ),
            settings: screenSettings(),
            viewer: viewer,
            enforcedReads: enforcedReads
        )
    }
}
