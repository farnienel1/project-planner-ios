//
//  ReportReads.swift
//  Project Planner
//
//  RULEBOOK §7 (owner 23 Dec, D-Q1; web `lib/weekly-report/reportReads.ts`): the Weekly report's and the Payrun
//  Snapshot's reads, kept apart from what they mean. A read that failed is told from one that found nothing, and
//  `reportReadsCheck` decides whether the report may be built and what it says.
//

import Foundation

/// A stored document, whole and as Firestore returned it.
struct StoredReportDocument {
    let id: String
    let data: [String: Any]
}

enum ReportReads {
    /// A person whose timesheets a report reads: the name shown when they could not be read, and the ids to read.
    struct Person {
        let name: String
        let userIds: [String]
    }

    struct Check: Equatable {
        /// False: nothing is built; the screen shows `message` with Retry.
        let ready: Bool
        let message: String?
    }

    /// `weeklyReportPersonName(user, null)`: first name and surname, else the email.
    static func personName(_ user: AppUser) -> String {
        let row: [String: Any] = ["firstName": user.firstName, "surname": user.surname, "email": user.email]
        return CanonicalBusinessEngine.callJSON("weeklyReportPersonName", arguments: [row, NSNull()]) as? String ?? user.email
    }

    /// Who has a stored change of employment type whose day is on no calendar (`employmentTypeChangeUnread`, RULEBOOK
    /// 1.190.0 §1): their pay cannot be worked out.
    static func employmentTypeUnreadNames(_ users: [AppUser]) -> [String] {
        users.filter { CanonicalBusinessEngine.employmentTypeChangeUnread($0) }.map { personName($0) }
    }

    /// Every document of `people` once, and the names of the people whose timesheets could not all be read: a sheet with a
    /// day no calendar has counts as not read (1.190.0). A person with no timesheet is a complete read of nothing.
    static func timesheets(
        of people: [Person],
        read: (String) async throws -> [StoredReportDocument]
    ) async -> (documents: [StoredReportDocument], failedNames: [String], unreadDates: [UnreadDateRecord]) {
        var documents: [StoredReportDocument] = []
        var unreadDates: [UnreadDateRecord] = []
        var seenDocuments = Set<String>()
        var askedIds = Set<String>()
        var failedIds = Set<String>()
        for person in people {
            for userId in person.userIds where askedIds.insert(userId).inserted {
                do {
                    let rows = try await read(userId)
                    for row in rows where seenDocuments.insert(row.id).inserted { documents.append(row) }
                    let unread = FigureDates.unread("settings", rows.map(\.data))
                    if !unread.isEmpty { failedIds.insert(userId) }
                    unreadDates += unread
                } catch {
                    failedIds.insert(userId)
                    NSLog("REPORT_TIMESHEETS_READ_FAILED user=%@ %@", userId, error.localizedDescription)
                }
            }
        }
        let failed = people.filter { person in person.userIds.contains { failedIds.contains($0) } }
        return (documents, failed.map(\.name), unreadDates)
    }

    /// `bookingsFailed` (1.166.0): whether the bookings a report reads could not be loaded, so that the phone still holds
    /// its own older copy. A read that failed is made again first and waited for, which is also what Retry does.
    @MainActor
    static func bookingsFailed(bookingStore: BookingStore, managerScheduleStore: ManagerScheduleStore) async -> Bool {
        func failed() -> Bool {
            bookingStore.lastLoadFailed || managerScheduleStore.lastLoadFailed
                || PayInputsLoad.bookingDatesUnread(organizationId: bookingStore.finishedLoadOrganizationId)
        }
        guard failed() else { return false }
        await PayInputsLoad.reloadBookings(bookingStore: bookingStore, managerScheduleStore: managerScheduleStore)
        return failed()
    }

    // MARK: The Weekly report's own lists (RULEBOOK 1.176.0 §7)

    /// One of the company's lists as a store holds it.
    struct CompanyList {
        /// The server answered the last read of it for the open company.
        let isLoaded: () -> Bool
        /// A read of it is running.
        let isLoading: () -> Bool
        /// Reads it from the server (it may return before the read has finished).
        let load: () async -> Void
    }

    /// Whether `list` could not be loaded, so that a report would be made from the phone's own older copy, or from none.
    /// A read in flight is waited for; a list that did not load is read again once, which is also what Retry does.
    @MainActor
    static func failed(_ list: CompanyList, waitSeconds: Double = PayInputsLoad.reloadWaitSeconds) async -> Bool {
        func finish() async {
            for _ in 0..<Int(waitSeconds / 0.1) {
                guard list.isLoading() else { return }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        if list.isLoaded() { return false }
        await finish()
        if list.isLoaded() { return false }
        await list.load()
        await finish()
        return !list.isLoaded()
    }

    /// The labour and manager site bookings from `periodStart` on. They count as loaded only when the server answered
    /// them (`PayInputsLoad.periodBookings`, as sign-off asks): a report made while they still download would be short.
    @MainActor
    static func periodBookings(
        firebaseBackend: FirebaseBackend,
        bookingStore: BookingStore,
        managerScheduleStore: ManagerScheduleStore,
        from periodStart: Date
    ) -> CompanyList {
        func state() -> (loaded: Bool, failed: Bool) {
            PayInputsLoad.periodBookings(
                firebaseBackend: firebaseBackend,
                bookingStore: bookingStore,
                managerScheduleStore: managerScheduleStore,
                from: periodStart
            )
        }
        return CompanyList(
            isLoaded: { state().loaded },
            // A read that took too long is answered from this phone's copy first; the live listener's server answer
            // follows. Offline there is nothing to wait for.
            isLoading: { !state().loaded && !state().failed && !bookingStore.isOffline },
            load: {
                await PayInputsLoad.reloadBookings(bookingStore: bookingStore, managerScheduleStore: managerScheduleStore)
            }
        )
    }

    /// Projects and small works.
    @MainActor
    static func jobs(firebaseBackend: FirebaseBackend, projectStore: ProjectStore) -> CompanyList {
        CompanyList(
            isLoaded: {
                organizationIdsMatch(projectStore.serverReadOrganizationId, firebaseBackend.currentOrganization?.firestoreDocumentId)
            },
            isLoading: { projectStore.isLoading },
            load: { projectStore.loadData() }
        )
    }

    /// The operatives list, which names people and joins their ids (RULEBOOK 1.186.0 §7).
    @MainActor
    static func operatives(operativeStore: OperativeStore) -> CompanyList {
        CompanyList(
            isLoaded: { operativeStore.operativesConfirmedByServer },
            isLoading: { operativeStore.isLoading },
            load: { await operativeStore.confirmOperativesFromServer() }
        )
    }

    /// The sub contractor firms, whose names the bookings do not hold (RULEBOOK 1.186.0 §7).
    @MainActor
    static func subcontractorFirms(firebaseBackend: FirebaseBackend, subcontractorStore: SubcontractorStore) -> CompanyList {
        CompanyList(
            isLoaded: {
                organizationIdsMatch(subcontractorStore.firmsServerReadOrganizationId, firebaseBackend.currentOrganization?.firestoreDocumentId)
            },
            isLoading: { subcontractorStore.isLoading },
            load: { await subcontractorStore.loadData() }
        )
    }

    /// The bookings of sub contractors.
    @MainActor
    static func subcontractors(firebaseBackend: FirebaseBackend, subcontractorStore: SubcontractorStore) -> CompanyList {
        CompanyList(
            isLoaded: {
                organizationIdsMatch(subcontractorStore.serverReadOrganizationId, firebaseBackend.currentOrganization?.firestoreDocumentId)
                    && !StoredDateReads.hasUnread("subcontractorBookings", organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId)
            },
            isLoading: { subcontractorStore.isLoading },
            load: { await subcontractorStore.loadData() }
        )
    }

    /// Annual leave.
    @MainActor
    static func leave(firebaseBackend: FirebaseBackend, holidayStore: HolidayStore) -> CompanyList {
        CompanyList(
            isLoaded: {
                organizationIdsMatch(holidayStore.serverReadOrganizationId, firebaseBackend.currentOrganization?.firestoreDocumentId)
                    && !StoredDateReads.hasUnread("holidayBookings", organizationId: firebaseBackend.currentOrganization?.firestoreDocumentId)
            },
            isLoading: { holidayStore.isLoading },
            load: { await holidayStore.loadData() }
        )
    }

    /// The bank holiday years of a period, from its day keys.
    static func years(startDayKey: String, endDayKey: String) -> [Int] {
        guard let first = Int(startDayKey.prefix(4)), let last = Int(endDayKey.prefix(4)), first <= last else { return [] }
        return Array(first...last)
    }

    /// `reportReadsCheck(input)`. Nil when the script did not answer (the report is not built either).
    static func check(
        bookingsFailed: Bool = false,
        settingsFailed: Bool = false,
        operativesFailed: Bool = false,
        subcontractorsFailed: Bool = false,
        leaveFailed: Bool = false,
        bankHolidaysFailed: Bool = false,
        payFailedNames: [String] = [],
        timesheetsFailedNames: [String] = [],
        payRateHistoryFailed: Bool = false,
        clashApprovalsFailed: Bool = false,
        payrunRecordsFailed: Bool = false
    ) -> Check? {
        let input: [String: Any] = [
            "bookingsFailed": bookingsFailed,
            "settingsFailed": settingsFailed,
            "operativesFailed": operativesFailed,
            "subcontractorsFailed": subcontractorsFailed,
            "leaveFailed": leaveFailed,
            "bankHolidaysFailed": bankHolidaysFailed,
            "payFailedNames": payFailedNames,
            "timesheetsFailedNames": timesheetsFailedNames,
            "payRateHistoryFailed": payRateHistoryFailed,
            "clashApprovalsFailed": clashApprovalsFailed,
            "payrunRecordsFailed": payrunRecordsFailed,
        ]
        guard let answer = CanonicalBusinessEngine.callJSON("reportReadsCheck", arguments: [input]) as? [String: Any],
              let ready = answer["ready"] as? Bool else { return nil }
        return Check(ready: ready, message: answer["message"] as? String)
    }
}
