//
//  Rulebook+BookingLeaveConflicts.swift
//  Project Planner
//
//  Rulebook 1.16.0 (docs/RULEBOOK.md §5, §9): annual leave on the days being booked. The rule is the packed
//  script's `bookingLeaveConflicts` (approved and pending leave whose window overlaps the booking slot, one row per
//  person-day); the labels are `ANNUAL_LEAVE_BOOKED_LABEL`, `ANNUAL_LEAVE_REQUESTED_LABEL` and the list heading
//  `BOOKING_CONFLICTS_HEADING`. Swift only maps the stores onto the inputs (leave as the reader returned it, the
//  organisation's standard day, the roster) and shows the result; every booking flow asks the booker to tick or drop
//  each row before it saves.
//

import Foundation

/// One `bookingLeaveConflicts` row.
nonisolated struct BookingLeaveConflict: Hashable, Sendable {
    /// The person id as given in `people` (the booking's stored `operativeId`, or a manager's users id).
    let personId: String
    let dayKey: String
    let leaveId: String
    /// `FULL DAY`, `AM` or `PM`.
    let leaveSlot: String
    /// `approved` or `pending`.
    let status: String
    let label: String

    var isPending: Bool { status == "pending" }

    /// "Annual leave booked · AM" / "Annual leave requested · Full day" (web `leaveConflictDetail`).
    var detail: String {
        let slot = leaveSlot == "FULL DAY" ? "Full day" : leaveSlot
        return "\(label) · \(slot)"
    }
}

extension CanonicalBusinessEngine {
    /// `bookingLeaveConflicts(input)`. Nil when the script did not answer.
    nonisolated static func bookingLeaveConflicts(_ input: [String: Any]) -> [BookingLeaveConflict]? {
        guard let rows = callJSON("bookingLeaveConflicts", arguments: [input]) as? [Any] else { return nil }
        return rows.compactMap { item in
            guard let row = item as? [String: Any],
                  let personId = row["personId"] as? String,
                  let dayKey = row["dayKey"] as? String else { return nil }
            return BookingLeaveConflict(
                personId: personId,
                dayKey: dayKey,
                leaveId: row["leaveId"] as? String ?? "",
                leaveSlot: row["leaveSlot"] as? String ?? "FULL DAY",
                status: row["status"] as? String ?? "approved",
                label: row["label"] as? String ?? ""
            )
        }
    }

    /// RULEBOOK 1.133.0 §5 (P76) `leaveCheckPersonForBooking(storedId, { accounts, operatives })`: the person the
    /// leave check reads for a booking stored under `storedId` — every id they go by, an Operatives row tied to an
    /// account by its stored link (`linkedUserId` / `userId` / `uid`) included. Nil when the script did not answer.
    nonisolated static func leaveCheckPersonForBooking(
        _ storedId: String,
        accounts: [[String: Any]],
        operatives: [[String: Any]]
    ) -> (id: String, userId: String?, operativeIds: [String], email: String?)? {
        guard let row = callJSON(
            "leaveCheckPersonForBooking",
            arguments: [storedId, ["accounts": accounts, "operatives": operatives]]
        ) as? [String: Any], let id = row["id"] as? String else { return nil }
        return (
            id: id,
            userId: row["userId"] as? String,
            operativeIds: (row["operativeIds"] as? [Any])?.compactMap { $0 as? String } ?? [],
            email: row["email"] as? String
        )
    }

    /// `BOOKING_CONFLICTS_HEADING`.
    nonisolated static var bookingConflictsHeading: String {
        constant("BOOKING_CONFLICTS_HEADING", as: String.self)
            ?? "Some selected days clash. Tick to confirm, or ✕ to drop that day."
    }
}

/// The inputs `bookingLeaveConflicts` reads, built from the app's stores. No rule is decided here.
enum BookingLeaveConflictInputs {
    /// One person being booked: `id` is the id the flow books under (stored `operativeId`, or a users id for a
    /// manager booking); `userId` / `operativeIds` / `email` are the other ids leave may be stored under.
    struct Person: Hashable {
        var id: String
        var userId: String?
        var operativeIds: [String] = []
        var email: String?

        var payload: [String: Any] {
            var row: [String: Any] = ["id": id, "operativeIds": operativeIds]
            if let userId, !userId.isEmpty { row["userId"] = userId }
            if let email, !email.isEmpty { row["email"] = email }
            return row
        }
    }

    /// The person behind an in-app operative id: its stored id, the linked account and that account's email.
    /// RULEBOOK 1.101.0 §11: a booking filed under the person's login account (`bookingPersonIdForWrite`) still finds
    /// leave stored under their Operatives row, and the reverse — every id the person goes by is passed
    /// (`bookingIdsForPerson`), never only the booking's one stored id.
    static func person(operativeId: UUID, operatives: [Operative], users: [AppUser]) -> Person {
        let stored = Booking.operativeMatchKey(for: operativeId)
        let samePerson = CanonicalBusinessEngine.bookingIdsForPerson(stored, bookingPersonInput(operatives: operatives, users: users)) ?? []
        let operative = operatives.first { $0.id == operativeId }
            ?? operatives.first { row in samePerson.contains { $0.caseInsensitiveCompare(row.documentId) == .orderedSame } }
        let email = (operative?.email ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let user = users.first { !email.isEmpty && $0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == email }
            ?? users.first { $0.id == stored }
        var operativeIds: [String] = []
        if let documentId = operative?.documentId, documentId != stored { operativeIds.append(documentId) }
        for id in samePerson where id.caseInsensitiveCompare(stored) != .orderedSame
            && !operativeIds.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) {
            operativeIds.append(id)
        }
        // RULEBOOK 1.133.0 (P76): the rule's `leaveCheckPersonForBooking` is laid over (a row linked to an account
        // by its stored link counts as that person).
        // Review of #370: the row's raw link is only a fallback for when the script does not answer; the rule checks
        // that a link agrees with the row's email, so a stale link never pulls in someone else's leave.
        return withLeaveCheckPerson(Person(
            id: stored,
            userId: user?.id,
            operativeIds: operativeIds,
            email: email.isEmpty ? user?.email : email
        ), operatives: operatives, users: users, rawLinkFallback: operative?.linkedUserId)
    }

    /// The rulebook's leave-check inputs (`leaveCheckPersonForBooking`): accounts `{ id, email, formerIds, aliasIds }`
    /// and Operatives rows `{ id, email, linkedUserId }`. Plain strings only.
    static func leaveCheckInputs(operatives: [Operative], users: [AppUser]) -> (accounts: [[String: Any]], operatives: [[String: Any]]) {
        let accounts: [[String: Any]] = users.map {
            ["id": $0.id, "email": $0.email, "formerIds": $0.formerUserIds, "aliasIds": $0.sameEmailUserIds]
        }
        let rows: [[String: Any]] = operatives.map { row in
            var out: [String: Any] = ["id": row.documentId, "email": row.email]
            if let link = row.linkedUserId?.trimmingCharacters(in: .whitespacesAndNewlines), !link.isEmpty {
                out["linkedUserId"] = link
            }
            return out
        }
        return (accounts, rows)
    }

    /// RULEBOOK 1.133.0 (P76): lays `leaveCheckPersonForBooking` over a person the flow built. Ids are only added
    /// (never fewer purple rows); `id` (the id the flow books under) never changes. When the rule answers, its `userId`
    /// wins (it uses a row's link only when the link agrees with the row's email); `rawLinkFallback` is used only when
    /// the script does not answer.
    static func withLeaveCheckPerson(
        _ person: Person, operatives: [Operative], users: [AppUser], rawLinkFallback: String? = nil
    ) -> Person {
        let inputs = leaveCheckInputs(operatives: operatives, users: users)
        return withLeaveCheckPerson(
            person, accounts: inputs.accounts, operativeRows: inputs.operatives, rawLinkFallback: rawLinkFallback
        )
    }

    /// The same, from the live roster and Operatives snapshots, for flows with no store at hand (Schedule wizard).
    static func withLeaveCheckPersonFromSnapshots(_ person: Person) -> Person {
        let accounts: [[String: Any]] = RulebookRosterSnapshot.users.map {
            ["id": $0.id, "email": $0.email, "formerIds": $0.formerUserIds, "aliasIds": $0.sameEmailUserIds]
        }
        let rows: [[String: Any]] = RulebookCatalogueOperativeSnapshot.rows.map { row in
            var out: [String: Any] = ["id": row["id"] as? String ?? "", "email": row["email"] as? String ?? ""]
            if let link = (row["linkedUserId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !link.isEmpty {
                out["linkedUserId"] = link
            }
            return out
        }
        return withLeaveCheckPerson(person, accounts: accounts, operativeRows: rows)
    }

    static func withLeaveCheckPerson(
        _ person: Person, accounts: [[String: Any]], operativeRows: [[String: Any]], rawLinkFallback: String? = nil
    ) -> Person {
        guard !person.id.isEmpty else { return person }
        guard let ruled = CanonicalBusinessEngine.leaveCheckPersonForBooking(
            person.id, accounts: accounts, operatives: operativeRows
        ) else {
            var out = person
            if (out.userId ?? "").isEmpty,
               let link = rawLinkFallback?.trimmingCharacters(in: .whitespacesAndNewlines), !link.isEmpty {
                out.userId = link
            }
            return out
        }
        var out = person
        for id in ruled.operativeIds where id.caseInsensitiveCompare(out.id) != .orderedSame
            && !out.operativeIds.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) {
            out.operativeIds.append(id)
        }
        if let userId = ruled.userId, !userId.isEmpty { out.userId = userId }
        if (out.email ?? "").isEmpty, let email = ruled.email, !email.isEmpty { out.email = email }
        return out
    }

    /// A manager / admin booked under their users id (manager site bookings, My Schedule).
    /// RULEBOOK 1.133.0 (P76, review of #370): the leave check runs here too (web runs it for manager bookings), so
    /// leave filed under a row linked to this account gives a purple row.
    static func person(user: AppUser, operatives: [Operative], users: [AppUser]) -> Person {
        withLeaveCheckPerson(
            Person(id: user.id, userId: user.id, operativeIds: [], email: user.email),
            operatives: operatives, users: users
        )
    }

    /// One leave record as the reader returned it (`labourHolidayInput`: stored ids, organisation-zone day keys),
    /// with its slot and status.
    static func holiday(_ holiday: HolidayBooking) -> [String: Any] {
        var row: [String: Any] = [
            "id": holiday.documentId,
            "startDayKey": holiday.startDayKey,
            "endDayKey": holiday.endDayKey,
            "timeSlot": holiday.timeSlot.rawValue,
            "status": holiday.status.rawValue,
        ]
        if let userId = holiday.userId, !userId.isEmpty { row["userId"] = userId }
        if let operativeId = holiday.operativeIdRaw, !operativeId.isEmpty { row["operativeId"] = operativeId }
        return row
    }

    /// Leave rows for `people` on `dates` for a booking with this slot. Empty when there is nothing to check or the
    /// script did not answer (the save then goes ahead as before; the warnings still pick the leave up).
    static func conflicts(
        people: [Person],
        dates: [Date],
        holidays: [HolidayBooking],
        users: [AppUser],
        policy: OrgPayrollTimePolicy,
        timeSlot: String?,
        workStartTime: String? = nil,
        workEndTime: String? = nil
    ) -> [BookingLeaveConflict] {
        guard !people.isEmpty, !dates.isEmpty, !holidays.isEmpty else { return [] }
        let dayKeys = Array(Set(dates.map { OrganizationRulebookContext.dayKey($0) })).sorted()
        // Only leave whose stored day range touches the booked days can produce a row, so only that leave is sent to
        // the script (the whole company's leave was serialised on every check). The rule itself stays the script's.
        guard let firstKey = dayKeys.first, let lastKey = dayKeys.last else { return [] }
        let nearby = holidays.filter { min($0.startDayKey, $0.endDayKey) <= lastKey && max($0.startDayKey, $0.endDayKey) >= firstKey }
        guard !nearby.isEmpty else { return [] }
        let day = CanonicalStandardDayInput(policy: policy)
        var input: [String: Any] = [
            "people": people.map(\.payload),
            "dayKeys": dayKeys,
            "holidays": nearby.map { holiday($0) },
            "timeZone": OrganizationRulebookContext.timeZoneIdentifier,
            "roster": RulebookPeople.roster(users),
        ]
        var dayInput: [String: Any] = [:]
        if let value = day.standardDayStart { dayInput["standardDayStart"] = value }
        if let value = day.standardDayEnd { dayInput["standardDayEnd"] = value }
        if let value = day.breakWindowStart { dayInput["breakWindowStart"] = value }
        if let value = day.breakWindowEnd { dayInput["breakWindowEnd"] = value }
        // RULEBOOK 1.23.0 §5: each booked day under its own working hours (`CanonicalBusinessEngine.bookingDayInput`, the
        // organisation's policy state); the one standard day only before an organisation is loaded.
        input["day"] = CanonicalBusinessEngine.openOrganizationPayrollPolicyState ?? dayInput
        if let timeSlot { input["timeSlot"] = timeSlot }
        if let workStartTime { input["workStartTime"] = workStartTime }
        if let workEndTime { input["workEndTime"] = workEndTime }
        return CanonicalBusinessEngine.bookingLeaveConflicts(input) ?? []
    }
}
