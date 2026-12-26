//
//  BankHolidayService.swift
//  Project Planner
//
//  Fetches public holidays from Nager.Date, caches per region/year for offline use.
//

import Combine
import Foundation

struct BankHolidayDay: Hashable, Codable, Sendable, Identifiable {
    /// Stable `yyyy-MM-dd` key used for calendar lookups (stored explicitly for cache round-trips).
    let dayKey: String
    let date: Date
    let name: String

    var id: String { dayKey }

    init(dayKey: String, date: Date, name: String) {
        self.dayKey = dayKey
        self.date = date
        self.name = name
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        date = try c.decode(Date.self, forKey: .date)
        name = try c.decode(String.self, forKey: .name)
        if let storedKey = try c.decodeIfPresent(String.self, forKey: .dayKey), !storedKey.isEmpty {
            dayKey = storedKey
        } else {
            dayKey = Self.dayKey(for: date)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case dayKey, date, name
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(dayKey, forKey: .dayKey)
        try c.encode(date, forKey: .date)
        try c.encode(name, forKey: .name)
    }

    /// Organisation-zone day key (§1: one business time zone).
    static func dayKey(for date: Date, calendar: Calendar = OrganizationRulebookContext.calendar) -> String {
        let day = calendar.startOfDay(for: date)
        let y = calendar.component(.year, from: day)
        let m = calendar.component(.month, from: day)
        let d = calendar.component(.day, from: day)
        return String(format: "%04d-%02d-%02d", y, m, d)
    }
}

@MainActor
final class BankHolidayService: ObservableObject {
    static let shared = BankHolidayService()

    @Published private(set) var holidaysByDayKey: [String: BankHolidayDay] = [:]
    @Published private(set) var isLoading = false
    @Published private(set) var lastErrorMessage: String?

    private var activeRegionId: String?
    /// The years loaded so far for `loadedScope` (organisation id | region id). A later load without `alsoYears`
    /// (Company details, leave defaults) keeps them instead of narrowing the set a leave screen asked for.
    private var loadedYears: Set<Int> = []
    private var loadedScope: String?
    /// Region and year answered with an empty list since the app started.
    private var emptyYearsAsked: Set<String> = []
    /// Bank holidays are organisation business days: organisation zone, not the device zone.
    private var calendar: Calendar { OrganizationRulebookContext.calendar }
    /// 5: rulebook 1.121.0 `bankHolidaysForRegion` decides each row (a cache built by the old Swift filter is refetched).
    private let cacheSchemaVersion = 5
    private let cacheFileName = "bank-holiday-cache-v4.json"
    private let urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 40
        return URLSession(configuration: config)
    }()

    private struct CacheFile: Codable {
        var regionId: String
        var schemaVersion: Int
        var years: [String: [BankHolidayDay]]
        var updatedAt: Date

        init(regionId: String, schemaVersion: Int, years: [String: [BankHolidayDay]], updatedAt: Date) {
            self.regionId = regionId
            self.schemaVersion = schemaVersion
            self.years = years
            self.updatedAt = updatedAt
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            regionId = try c.decode(String.self, forKey: .regionId)
            schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 0
            years = try c.decode([String: [BankHolidayDay]].self, forKey: .years)
            updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        }
    }

    /// The open organisation's own load (organisation id | region id) and its task. Warnings wait for it before listing
    /// unbooked people (RULEBOOK 1.120.1: an unbooked row worked out before the bank holidays load lists everyone on one).
    private var organizationLoadKey: String?
    private var organizationLoad: Task<Void, Never>?

    private init() {}

    /// Called on every `FirebaseBackend.currentOrganization` change. A new organisation or region drops the previous
    /// company's dates first (AGENTS rule 2), then loads its own region (`resolvedBankHolidayRegion`: the stored region,
    /// else the country default, England & Wales for GB). A failed fetch counts as loaded with no holidays (owner, 8 Dec).
    func organizationDidChange(_ organization: Organization?) {
        guard let organization,
              let region = CanonicalBusinessEngine.resolvedBankHolidayRegion(for: organization) else {
            guard organizationLoadKey != nil else { return }
            organizationLoadKey = nil
            organizationLoad?.cancel()
            organizationLoad = nil
            clearPublishedHolidays()
            return
        }
        let key = Self.loadScope(organizationId: organization.firestoreDocumentId, regionId: region.id)
        guard key != organizationLoadKey else { return }
        let hadPrevious = organizationLoadKey != nil
        organizationLoadKey = key
        organizationLoad?.cancel()
        if hadPrevious { clearPublishedHolidays() }
        organizationLoad = Task { [weak self] in
            await self?.ensureLoaded(region: region)
        }
    }

    /// Waits for the open organisation's bank holidays (loaded, failed, or `timeoutSeconds` passed, whichever is first).
    func waitForOrganizationHolidays(timeoutSeconds: Double = 10) async {
        guard let load = organizationLoad else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await load.value }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000)) }
            await group.next()
            group.cancelAll()
        }
    }

    private func clearPublishedHolidays() {
        activeRegionId = nil
        loadedYears = []
        loadedScope = nil
        holidaysByDayKey = [:]
        OrganizationBankHolidays.update([])
    }

    func holidays(for region: BankHolidayRegion, referenceDate: Date = Date()) async -> [BankHolidayDay] {
        await ensureLoaded(region: region, referenceDate: referenceDate)
        return holidaysByDayKey.values.sorted { $0.date < $1.date }
    }

    func holiday(on day: Date) -> BankHolidayDay? {
        holidaysByDayKey[BankHolidayDay.dayKey(for: calendar.startOfDay(for: day), calendar: calendar)]
    }

    func invalidateCache(for regionId: String) {
        let url = cacheFileURL(regionId: regionId)
        try? FileManager.default.removeItem(at: url)
        if activeRegionId == regionId {
            clearPublishedHolidays()
        }
    }

    /// `alsoYears`: more calendar years to load and keep — a leave balance passes
    /// `CanonicalBusinessEngine.leaveBalanceBankHolidayYears(for:)` (RULEBOOK 1.35.0 `myProfileBankHolidayRange`: the
    /// previous leave year too, for carry-over), so paging the calendar never drops them.
    func ensureLoaded(
        region: BankHolidayRegion,
        referenceDate: Date = Date(),
        forceRefresh: Bool = false,
        alsoYears: [Int] = []
    ) async {
        let scope = Self.loadScope(organizationId: OrganizationRulebookContext.organizationId, regionId: region.id)
        let years = Self.yearsToLoad(
            requested: Self.prefetchYears(for: referenceDate, calendar: calendar) + alsoYears,
            previouslyLoaded: loadedScope == scope ? loadedYears : []
        )
        defer {
            loadedScope = scope
            loadedYears = Set(years)
        }

        if forceRefresh {
            invalidateCache(for: region.id)
        }

        let cacheValid = !forceRefresh
            && activeRegionId == region.id
            && yearsToAsk(years, regionId: region.id).isEmpty

        if cacheValid {
            loadMergedCache(regionId: region.id, years: years)
            return
        }

        isLoading = true
        lastErrorMessage = nil
        defer { isLoading = false }

        await saveMissingYears(years, region: region, forceRefresh: forceRefresh)
        // A load replaced by another organisation's (`organizationDidChange`) keeps its cache but never publishes.
        guard !Task.isCancelled else { return }
        activeRegionId = region.id
        loadMergedCache(regionId: region.id, years: years)

        // A country with no list has none (`bankHolidayServiceAnswer`): nothing failed, so nothing is said.
        if holidaysByDayKey.isEmpty, lastErrorMessage == nil, !hasYears(years, regionId: region.id) {
            lastErrorMessage = "No bank holidays could be loaded for \(region.title). Check your connection and try again."
        }
    }

    /// RULEBOOK 1.176.0 §4.1, §7: whether the bank holidays of `years` are known, for a report over them. The years this
    /// phone holds no list for are asked for (once again when that failed) and shown with those already loaded, so
    /// `OrganizationBankHolidays.dayKeys` covers the report. False: they could not be loaded and no copy is saved.
    func loadYearsForReport(_ years: [Int], region: BankHolidayRegion) async -> Bool {
        let organizationId = OrganizationRulebookContext.organizationId
        await waitForOrganizationHolidays()
        for _ in 0..<2 where !hasYears(years, regionId: region.id) {
            await saveMissingYears(years, region: region)
        }
        // Another company was opened meanwhile: its own load decides what is shown.
        guard OrganizationRulebookContext.organizationId == organizationId,
              hasYears(years, regionId: region.id) else { return false }
        let scope = Self.loadScope(organizationId: organizationId, regionId: region.id)
        let shown = Self.yearsToLoad(requested: years, previouslyLoaded: loadedScope == scope ? loadedYears : [])
        loadedScope = scope
        loadedYears = Set(shown)
        activeRegionId = region.id
        loadMergedCache(regionId: region.id, years: shown)
        return true
    }

    /// Whether this phone holds the list of each of `years`. An empty list counts: that country has none that year.
    private func hasYears(_ years: [Int], regionId: String) -> Bool {
        guard let cache = readCache(regionId: regionId), cache.schemaVersion >= cacheSchemaVersion else { return false }
        return years.allSatisfy { cache.years[String($0)] != nil }
    }

    /// The years to ask the service for: those with no saved list, and those saved as empty that have not been asked for
    /// since the app started (a list the service adds later is then found).
    private func yearsToAsk(_ years: [Int], regionId: String) -> [Int] {
        guard let cache = readCache(regionId: regionId), cache.schemaVersion >= cacheSchemaVersion else { return years }
        return years.filter { year in
            guard let saved = cache.years[String(year)] else { return true }
            return saved.isEmpty && !emptyYearsAsked.contains(Self.yearKey(regionId: regionId, year: year))
        }
    }

    private static func yearKey(regionId: String, year: Int) -> String { "\(regionId)|\(year)" }

    /// Asks the service for the years of `region` that need it (`yearsToAsk`; all of them with `forceRefresh`) and saves
    /// the answers. A year that did not load keeps what was saved, so it is asked for again next time.
    private func saveMissingYears(_ years: [Int], region: BankHolidayRegion, forceRefresh: Bool = false) async {
        var fetched: [String: [BankHolidayDay]] = [:]
        for year in forceRefresh ? years : yearsToAsk(years, regionId: region.id) {
            do {
                let list = try await fetchYear(region: region, year: year)
                fetched[String(year)] = list
                if list.isEmpty { emptyYearsAsked.insert(Self.yearKey(regionId: region.id, year: year)) }
            } catch {
                lastErrorMessage = error.localizedDescription
                print("🔥🔥🔥 DEBUG: Bank holiday fetch failed for \(region.id) \(year): \(error.localizedDescription)")
            }
        }
        // Read again: another load may have saved years while this one waited.
        var cache = readCache(regionId: region.id)
            ?? CacheFile(regionId: region.id, schemaVersion: cacheSchemaVersion, years: [:], updatedAt: Date())
        if cache.schemaVersion < cacheSchemaVersion { cache.years = [:] }
        cache.years.merge(fetched) { _, new in new }
        cache.schemaVersion = cacheSchemaVersion
        cache.updatedAt = Date()
        writeCache(cache)
    }

    /// Which loaded years a load keeps: organisation and region together. Another organisation or region starts afresh.
    nonisolated static func loadScope(organizationId: String?, regionId: String) -> String {
        "\((organizationId ?? "").lowercased())|\(regionId)"
    }

    /// The years to load: those asked for now plus those already loaded for the same organisation and region (a union,
    /// so one screen never drops the years another asked for).
    nonisolated static func yearsToLoad(requested: [Int], previouslyLoaded: Set<Int>) -> [Int] {
        Array(Set(requested).union(previouslyLoaded)).sorted()
    }

    /// Prior year plus current and two years ahead (leave years often span calendar years).
    static func prefetchYears(for referenceDate: Date, calendar: Calendar = OrganizationRulebookContext.calendar) -> [Int] {
        let year = calendar.component(.year, from: referenceDate)
        return [year - 1, year, year + 1, year + 2]
    }

    private func loadMergedCache(regionId: String, years: [Int]) {
        guard let cache = readCache(regionId: regionId),
              cache.schemaVersion >= cacheSchemaVersion else {
            holidaysByDayKey = [:]
            OrganizationBankHolidays.update([])
            return
        }
        var merged: [String: BankHolidayDay] = [:]
        for year in years {
            for day in cache.years[String(year)] ?? [] {
                merged[day.dayKey] = day
            }
        }
        holidaysByDayKey = merged
        OrganizationBankHolidays.update(Array(merged.keys))
        objectWillChange.send()
    }

    private func fetchYear(region: BankHolidayRegion, year: Int) async throws -> [BankHolidayDay] {
        guard let url = URL(string: "https://date.nager.at/api/v3/PublicHolidays/\(year)/\(region.countryCode)") else {
            throw URLError(.badURL)
        }
        let (data, response) = try await urlSession.data(from: url)
        // RULEBOOK 1.176.0 §4.1 `bankHolidayServiceAnswer`: a country the service has no list for has no bank holidays;
        // any other refusal means they did not load.
        switch (response as? HTTPURLResponse).flatMap({ CanonicalBusinessEngine.bankHolidayServiceAnswer(httpStatus: $0.statusCode) }) {
        case .list?: break
        case .noList?: return []
        case .failed?, nil: throw URLError(.badServerResponse)
        }
        // RULEBOOK 1.121.0 §4.1: the raw Nager rows go to `bankHolidaysForRegion` unchanged (a row without `counties`
        // or `countryCode` reaches the rule as web passes it); the rule decides which rows are the region's days.
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        guard let holidays = CanonicalBusinessEngine.bankHolidaysForRegion(nagerRows: rows, region: region.id) else {
            throw URLError(.cannotDecodeContentData)
        }
        return holidays.compactMap { holiday -> BankHolidayDay? in
            guard let sod = Self.parseHolidayDateString(holiday.dayKey, calendar: calendar) else { return nil }
            return BankHolidayDay(dayKey: holiday.dayKey, date: sod, name: holiday.name)
        }
    }

    /// Parses `"yyyy-MM-dd"` as an organisation-zone calendar day (avoids UTC day-shift bugs).
    private static func parseHolidayDateString(_ string: String, calendar: Calendar) -> Date? {
        let parts = string.split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]),
              let m = Int(parts[1]),
              let d = Int(parts[2]) else { return nil }
        return calendar.date(from: DateComponents(year: y, month: m, day: d)).map { calendar.startOfDay(for: $0) }
    }

    private var cacheDirectoryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("BankHolidayCache", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private func cacheFileURL(regionId: String) -> URL {
        let safe = regionId.replacingOccurrences(of: "/", with: "_")
        return cacheDirectoryURL.appendingPathComponent("\(safe)-\(cacheFileName)")
    }

    private func readCache(regionId: String) -> CacheFile? {
        let url = cacheFileURL(regionId: regionId)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CacheFile.self, from: data)
    }

    private func writeCache(_ cache: CacheFile) {
        let url = cacheFileURL(regionId: cache.regionId)
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
