//
//  ReportReads.swift
//  Project Planner
//
//  RULEBOOK §7 (owner 23 Dec, D-Q1; web `lib/weekly-report/reportReads.ts`): the Weekly report's and the Payrun
//  Snapshot's timesheet reads, kept apart from what they mean. A read that failed is told from one that found nothing,
//  and `reportReadsCheck` decides whether the report may be built and what it says.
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

    /// Every document of `people` once, and the names of the people whose timesheets could not all be read. A person
    /// with no timesheet is a complete read of nothing.
    static func timesheets(
        of people: [Person],
        read: (String) async throws -> [StoredReportDocument]
    ) async -> (documents: [StoredReportDocument], failedNames: [String]) {
        var documents: [StoredReportDocument] = []
        var seenDocuments = Set<String>()
        var askedIds = Set<String>()
        var failedIds = Set<String>()
        for person in people {
            for userId in person.userIds where askedIds.insert(userId).inserted {
                do {
                    let rows = try await read(userId)
                    for row in rows where seenDocuments.insert(row.id).inserted { documents.append(row) }
                } catch {
                    failedIds.insert(userId)
                    NSLog("REPORT_TIMESHEETS_READ_FAILED user=%@ %@", userId, error.localizedDescription)
                }
            }
        }
        let failed = people.filter { person in person.userIds.contains { failedIds.contains($0) } }
        return (documents, failed.map(\.name))
    }

    /// `bookingsFailed` (1.166.0): whether the bookings a report reads could not be loaded, so that the phone still holds
    /// its own older copy. A read that failed is made again first and waited for, which is also what Retry does.
    @MainActor
    static func bookingsFailed(bookingStore: BookingStore, managerScheduleStore: ManagerScheduleStore) async -> Bool {
        func failed() -> Bool { bookingStore.lastLoadFailed || managerScheduleStore.lastLoadFailed }
        guard failed() else { return false }
        await PayInputsLoad.reloadBookings(bookingStore: bookingStore, managerScheduleStore: managerScheduleStore)
        return failed()
    }

    /// `reportReadsCheck(input)`. Nil when the script did not answer (the report is not built either).
    static func check(
        bookingsFailed: Bool = false,
        timesheetsFailedNames: [String] = [],
        payRateHistoryFailed: Bool = false,
        clashApprovalsFailed: Bool = false,
        payrunRecordsFailed: Bool = false
    ) -> Check? {
        let input: [String: Any] = [
            "bookingsFailed": bookingsFailed,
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
