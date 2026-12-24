//
//  Rulebook+JobActiveUsers.swift
//  Project Planner
//
//  RULEBOOK 1.160.0 §21 (owner 23 Dec; web `lib/canonical/jobActiveUsers.ts`): everyone booked on a job, one row per
//  person, counted exactly as the job's tile counts them, and who may open that list. Swift maps the records onto plain
//  values and shows the answer; no rule is decided here.
//

import Foundation

nonisolated enum RulebookJobActiveUserKind: String, Decodable, Sendable {
    case operative, staff, subcontractor
}

/// One booking of a `RulebookJobActiveUser`, newest first.
nonisolated struct RulebookJobActiveUserDay: Decodable, Hashable, Sendable {
    let bookingId: String
}

/// One row of `jobActiveUsers`.
nonisolated struct RulebookJobActiveUser: Decodable, Hashable, Sendable, Identifiable {
    let id: String
    let kind: RulebookJobActiveUserKind
    /// Nobody in the company was found: `name` reads "Former: Jane Smith" or "Unknown person · 6A9632BA".
    let unresolved: Bool
    let name: String
    let subtitle: String
    let bookingCount: Int
    /// Different days booked: two bookings on one day are one day.
    let days: Int
    /// Paid hours to the nearest half hour ("12.5").
    let hoursText: String
    let firstDateMs: Double
    let lastDateMs: Double
    let dayRows: [RulebookJobActiveUserDay]

    var firstDate: Date { Date(timeIntervalSince1970: firstDateMs / 1000) }
    var lastDate: Date { Date(timeIntervalSince1970: lastDateMs / 1000) }
}

/// Who a job's bookings may belong to. The job's tile and its Active users list read the same people, so they agree.
struct JobActiveUsersPeople {
    var users: [[String: Any]]
    var operatives: [[String: Any]]
    var managers: [[String: Any]]
    /// The organisation's `deletedPeople` (`FirebaseBackend.loadFormerPeople`).
    var formerPeople: [[String: Any]]

    init(users: [AppUser], operatives: [Operative], managers: [Manager], formerPeople: [[String: Any]]) {
        self.users = users.map { RulebookRosterLists.levelRow($0) }
        self.operatives = operatives.map {
            ["id": $0.documentId, "firstName": $0.firstName, "lastName": $0.lastName, "email": $0.email] as [String: Any]
        }
        self.managers = managers.map {
            ["id": $0.firestoreDocumentId, "name": "\($0.firstName) \($0.lastName)", "email": $0.email] as [String: Any]
        }
        self.formerPeople = formerPeople
    }

    /// `jobTileBadges` `people`: the rows `jobActiveUsers` folds.
    var foldRows: [[String: Any]] { users + operatives + managers }
}

/// `jobActiveUsers` input from this app's records.
enum JobActiveUsersInput {
    static func make(
        jobId: UUID,
        bookings: [Booking],
        managerSiteBookings: [ManagerSiteBooking],
        subcontractorBookings: [SubcontractorBooking],
        people: JobActiveUsersPeople,
        subcontractors: [Subcontractor]
    ) -> [String: Any] {
        let job = jobId.uuidString
        return [
            "job": ["id": job],
            "bookings": bookings.filter { $0.projectId == jobId }.map { booking -> [String: Any] in
                var row = hours(
                    booking.id, booking.date, booking.timeSlot.rawValue,
                    booking.workStartTime, booking.workEndTime, booking.isBreakRemoved, booking.otMultiplierOverride
                )
                row["projectId"] = job
                row["operativeId"] = Booking.operativeMatchKey(for: booking.operativeId)
                row["status"] = booking.status.rawValue
                return row
            },
            "managerSiteBookings": managerSiteBookings.filter { $0.locationId == jobId }.map { booking -> [String: Any] in
                var row = hours(
                    booking.id, booking.date, booking.timeSlot.rawValue,
                    booking.workStartTime, booking.workEndTime, booking.isBreakRemoved, booking.otMultiplierOverride
                )
                row["locationId"] = job
                row["locationType"] = booking.locationType.rawValue
                row["userId"] = booking.userId
                return row
            },
            "subcontractorBookings": subcontractorBookings.filter { $0.projectId == jobId }.map { booking -> [String: Any] in
                var row = hours(
                    booking.id, booking.date, booking.timeSlot.rawValue,
                    booking.workStartTime, booking.workEndTime, booking.isBreakRemoved, nil
                )
                row["projectId"] = job
                row["subcontractorId"] = booking.subcontractorId.uuidString
                row["status"] = booking.status.rawValue
                return row
            },
            "roster": [
                "users": people.users,
                "operatives": people.operatives,
                "managers": people.managers,
                "formerPeople": people.formerPeople,
                "subcontractors": subcontractors.map {
                    ["id": $0.id.uuidString, "name": $0.name, "subcontractorType": $0.subcontractorType] as [String: Any]
                },
            ] as [String: Any],
            "policyState": RulebookJSON.orNull(CanonicalBusinessEngine.openOrganizationPayrollPolicyState),
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
        ]
    }

    private static func hours(
        _ id: UUID, _ date: Date, _ timeSlot: String, _ start: String?, _ end: String?, _ breakRemoved: Bool, _ rate: Double?
    ) -> [String: Any] {
        [
            "id": id.uuidString,
            "dateMs": date.timeIntervalSince1970 * 1000,
            "timeSlot": timeSlot,
            "workStartTime": RulebookJSON.orNull(start),
            "workEndTime": RulebookJSON.orNull(end),
            "isBreakRemoved": breakRemoved,
            "otMultiplierOverride": RulebookJSON.orNull(rate),
        ]
    }
}

extension CanonicalBusinessEngine {
    nonisolated private static let activeUsersMemo = RulebookAnswerMemo<String, [RulebookJobActiveUser]>(limit: 16)
    nonisolated private static let activeUsersViewMemo = RulebookAnswerMemo<String, Bool>(limit: 64)

    /// RULEBOOK 1.160.0 §21 `jobActiveUsers(input).people`, by name, memoised by the exact input. Nil when the script did
    /// not answer.
    nonisolated static func jobActiveUsers(_ input: [String: Any]) -> [RulebookJobActiveUser]? {
        guard let key = rulebookMemoKey(input) else { return nil }
        return activeUsersMemo.value(for: key) {
            guard let answer = callJSON("jobActiveUsers", arguments: [input]) as? [String: Any] else { return nil }
            return RulebookJSON.decode([RulebookJobActiveUser].self, from: answer["people"])
        }
    }

    /// RULEBOOK 1.160.0 §21 `canViewJobActiveUsers(viewer, job, managers, roster)`: admins, and any manager of the job
    /// linked by any id they go by. Memoised by the exact input. False when the script did not answer.
    nonisolated static func canViewJobActiveUsers(
        viewer: [String: Any],
        job: [String: Any],
        managers: [[String: Any]],
        roster: [[String: Any]]
    ) -> Bool {
        let arguments: [Any] = [viewer, job, managers, roster]
        guard let key = rulebookMemoKey(arguments) else { return false }
        return activeUsersViewMemo.value(for: key) { callJSON("canViewJobActiveUsers", arguments: arguments) as? Bool } ?? false
    }
}
