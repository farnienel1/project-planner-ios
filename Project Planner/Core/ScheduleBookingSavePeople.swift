//
//  ScheduleBookingSavePeople.swift
//  Project Planner
//
//  Schedule booking: where each ticked person is saved. The people list (`ScheduleBookablePersonBuilder.build`) also
//  holds a manager or admin with no active Operatives row. They have no labour row to book, so the save used to leave
//  them out without a word. They are booked as the website's wizard books them (`ScheduleOperativeForm.tsx`): a
//  `managerSiteBookings` document, decided by the rulebook's `scheduleQuickAddTarget` (RULEBOOK 1.127.0 §21).
//

import Foundation

/// `scheduleQuickAddTarget(input)`: the collection a person picked for a job is booked in, and the id it is filed under.
nonisolated struct RulebookQuickAddTarget: Equatable, Sendable {
    /// `bookings` or `managerSiteBookings`.
    var collection: String
    /// Labour `operativeId`, manager `userId`, as stored.
    var personId: String
    /// `project` or `small_work`; manager bookings only.
    var locationType: String?
}

extension CanonicalBusinessEngine {
    /// `scheduleQuickAddTarget({ personIds, jobCollection, organizationId, users, operatives })`. Nil when the rule says
    /// the person cannot be booked, or the script did not answer.
    static func scheduleQuickAddTarget(
        personIds: [String],
        smallWorks: Bool,
        organizationId: String?,
        users: [AppUser],
        operatives: [Operative]
    ) -> RulebookQuickAddTarget? {
        let input: [String: Any] = [
            "personIds": personIds,
            "jobCollection": smallWorks ? "smallWorks" : "projects",
            "organizationId": organizationId ?? "",
            "users": users.map { user -> [String: Any] in
                var row = RulebookRosterLists.levelRow(user)
                row["organizationId"] = user.storedOrganizationId.map { $0 as Any } ?? NSNull()
                return row
            },
            "operatives": operatives.map { operative -> [String: Any] in
                var row = operative.catalogueOperativeRow
                row["firstName"] = operative.firstName
                row["lastName"] = operative.lastName
                return row
            },
        ]
        guard let answer = callJSON("scheduleQuickAddTarget", arguments: [input]) as? [String: Any],
              let collection = answer["collection"] as? String,
              let personId = answer["personId"] as? String, !personId.isEmpty else { return nil }
        return RulebookQuickAddTarget(collection: collection, personId: personId, locationType: answer["locationType"] as? String)
    }
}

/// One ticked person of a Schedule booking save.
struct ScheduleBookingSavePerson: Equatable {
    enum Target: Equatable {
        /// A labour booking (`bookings`) under this in-app id.
        case labour(operativeId: UUID)
        /// A manager booking (`managerSiteBookings`) under this account.
        case manager(userId: String, locationType: ManagerLocationType)
        /// Not saved, with why: said on screen, never left out silently.
        case refused(String)
    }

    /// The people-list id: the selection, hours and clash rows are kept under it.
    let listId: UUID
    let target: Target

    var isLabour: Bool {
        if case .labour = target { return true }
        return false
    }
}

enum ScheduleBookingSavePeople {
    /// A ticked person who is no longer on the people list (their account changed while the screen was open).
    static let noLongerListedMessage = "Someone you picked is no longer on the people list. Pick the people again."

    /// Until the Operatives list has loaded, "no Operatives row" is not known, so nobody is filed as a manager booking.
    static let stillLoadingMessage = "The people list is still loading. Try again in a moment."

    static func cannotBeBookedMessage(_ name: String) -> String {
        "\(name) cannot be booked from here."
    }

    /// The sentence of the website's wizard (`ScheduleOperativeForm.tsx`).
    static let jobNotBookableMessage = "This job can't be booked: it is inactive, or you don't manage it."

    /// A day somebody in the edited group has no booking on yet: refused where the job takes no new booking. The days
    /// already booked are edits and are saved.
    static func newDayRefusal(jobTakesNewBookings: Bool) -> BookingSaveResult? {
        jobTakesNewBookings ? nil : .refused(jobNotBookableMessage)
    }

    /// RULEBOOK §21 `bookableJobs`: a job that takes no new booking (`jobTakesNewBookings` false: `ScheduleGridTapGate`)
    /// keeps the people of the group being edited, whose bookings are changed; anyone added to them is not booked.
    static func stopNewPeople(
        _ people: [ScheduleBookingSavePerson], alreadyBooked: Set<UUID>, jobTakesNewBookings: Bool
    ) -> [ScheduleBookingSavePerson] {
        guard !jobTakesNewBookings else { return people }
        return people.map { person in
            if case .refused = person.target { return person }
            return alreadyBooked.contains(person.listId)
                ? person
                : ScheduleBookingSavePerson(listId: person.listId, target: .refused(jobNotBookableMessage))
        }
    }

    /// Every ticked person, each with where they are saved. Anyone with an Operatives row or an operative account
    /// (`labour`, the screen's own rows) is a labour booking exactly as before; the rulebook is asked only for the rest.
    static func resolve(
        ticked: Set<UUID>,
        people: [ScheduleBookablePerson],
        labour: [Operative],
        target: (ScheduleBookablePerson) -> ScheduleBookingSavePerson.Target
    ) -> [ScheduleBookingSavePerson] {
        var out = labour.filter { ticked.contains($0.id) }
            .map { ScheduleBookingSavePerson(listId: $0.id, target: .labour(operativeId: $0.id)) }
        var left = ticked.subtracting(out.map(\.listId))
        for person in people where left.contains(person.operativeId) {
            left.remove(person.operativeId)
            out.append(ScheduleBookingSavePerson(listId: person.operativeId, target: target(person)))
        }
        return out + left.sorted { $0.uuidString < $1.uuidString }
            .map { ScheduleBookingSavePerson(listId: $0, target: .refused(noLongerListedMessage)) }
    }

    /// `resolve` with the rulebook's answer for the people this phone holds.
    static func resolve(
        ticked: Set<UUID>,
        people: [ScheduleBookablePerson],
        labour: [Operative],
        smallWorks: Bool,
        organizationId: String?,
        users: [AppUser],
        operatives: [Operative],
        operativesLoaded: Bool
    ) -> [ScheduleBookingSavePerson] {
        resolve(ticked: ticked, people: people, labour: labour) { person in
            guard operativesLoaded else { return .refused(stillLoadingMessage) }
            return saveTarget(for: person, answer: CanonicalBusinessEngine.scheduleQuickAddTarget(
                personIds: [person.userId ?? Booking.operativeMatchKey(for: person.operativeId)],
                smallWorks: smallWorks,
                organizationId: organizationId,
                users: users,
                operatives: operatives
            ))
        }
    }

    static func saveTarget(
        for person: ScheduleBookablePerson, answer: RulebookQuickAddTarget?
    ) -> ScheduleBookingSavePerson.Target {
        switch answer?.collection {
        case "bookings":
            return .labour(operativeId: Booking.internalOperativeId(for: answer?.personId ?? ""))
        case "managerSiteBookings":
            if let answer, let location = answer.locationType.flatMap({ ManagerLocationType(rawValue: $0) }) {
                return .manager(userId: answer.personId, locationType: location)
            }
            return .refused(cannotBeBookedMessage(person.name))
        default:
            return .refused(cannotBeBookedMessage(person.name))
        }
    }
}

/// What a Schedule booking save answered for one person on one day (no day: for the person as a whole).
struct ScheduleBookingAnswer {
    let person: UUID
    var day: Date?
    let result: BookingSaveResult

    /// Why bookings were refused. With several people the refused are named, and who is booked is said too; the days are
    /// added for somebody whose days did not all go the same way. Nil when nothing was refused.
    static func refusalMessage(_ answers: [ScheduleBookingAnswer], name: (UUID) -> String?) -> String? {
        var people: [UUID] = []
        for answer in answers where !people.contains(answer.person) { people.append(answer.person) }
        func days(_ rows: [ScheduleBookingAnswer]) -> [String] {
            rows.compactMap(\.day).sorted().map { ScheduleConflictRow.dayTitle($0) }
        }
        var refused: [BookLabourRefusals.Row] = []
        var saved: [String] = []
        for person in people {
            let own = answers.filter { $0.person == person }
            let kept = own.filter { $0.result.keepsBooking }
            var reasons: [String] = []
            for answer in own {
                if case .refused(let reason) = answer.result, !reasons.contains(reason) { reasons.append(reason) }
            }
            let who = people.count > 1 ? (name(person) ?? "") : ""
            func label(_ rows: [ScheduleBookingAnswer]) -> String {
                let dayNames = days(rows)
                if who.isEmpty || dayNames.isEmpty || (kept.isEmpty && reasons.count == 1) || reasons.isEmpty { return who }
                return "\(who) (\(dayNames.joined(separator: ", ")))"
            }
            for reason in reasons {
                refused.append(BookLabourRefusals.Row(name: label(own.filter { $0.result == .refused(reason) }), reason: reason))
            }
            if !kept.isEmpty { saved += who.isEmpty ? days(kept) : [label(kept)] }
        }
        guard !refused.isEmpty else { return nil }
        return ScheduleBookingSaveOutcome.partlySavedMessage(
            BookLabourRefusals.message(refused, severalPicked: people.count > 1), saved: saved
        )
    }
}

/// One manager booking of a Schedule booking save, with the bookings its Replace removes.
struct ScheduleManagerBookingEntry {
    let booking: ManagerSiteBooking
    let refs: [RulebookBookingReplaceRef]

    /// The booking the website's wizard writes for a manager: the person's account, the job, the slot with its times,
    /// break and rate. `choice.otMultiplierOverride` is already what is stored (`createOtMultiplierOverride`).
    static func booking(
        userId: String,
        locationType: ManagerLocationType,
        jobId: UUID,
        date: Date,
        choice: OperativeDayBookingChoice
    ) -> ManagerSiteBooking {
        ManagerSiteBooking(
            userId: userId,
            date: OrganizationRulebookContext.calendar.startOfDay(for: date),
            timeSlot: ScheduleBookingEditSave.managerTimeSlot(choice.timeSlot),
            locationType: locationType,
            locationId: jobId,
            workStartTime: choice.workStartTime,
            workEndTime: choice.workEndTime,
            isBreakRemoved: choice.isBreakRemoved,
            otMultiplierOverride: choice.otMultiplierOverride
        )
    }

    /// The same booking is already saved (RULEBOOK 1.20.2 §2 `isSameBookingRequest`, the overtime rate included):
    /// nothing new to save for that day, as for a labour booking.
    static func isAlreadySaved(_ booking: ManagerSiteBooking, in existing: [ManagerSiteBooking]) -> Bool {
        existing.contains { CanonicalBusinessEngine.isSameBookingRequest($0.bookingRequest, booking.bookingRequest) }
    }
}

extension ManagerScheduleStore {
    /// Saves the manager bookings of one Schedule booking Confirm in date order. Replace as for labour bookings (review
    /// 1.41 #10): a booking overlapping two selected days is replaced once, on the first day that saves. Every entry
    /// has its own outcome. A manager booked by somebody else is told by the store (`ManagerBookedNotice`, 1.188.0 point 66).
    func saveScheduleBookings(
        _ entries: [ScheduleManagerBookingEntry],
        labourBookings: [Booking],
        organizationId: String?,
        session: BookingWriteSession
    ) async -> [BookingSaveResult] {
        var results: [BookingSaveResult] = []
        var alreadyReplaced = Set<String>()
        for entry in entries.sorted(by: { $0.booking.date < $1.booking.date }) {
            let refs = entry.refs.filter { !alreadyReplaced.contains("\($0.collection)/\($0.bookingId.lowercased())") }
            let result: BookingSaveResult
            if refs.isEmpty {
                result = await saveBookingReportingProblem(entry.booking, organizationId: organizationId, session: session)
            } else if let problem = await saveBookingReplacing(entry.booking, replaces: refs, labourBookings: labourBookings) {
                result = .refused(problem)
            } else {
                for ref in refs { alreadyReplaced.insert("\(ref.collection)/\(ref.bookingId.lowercased())") }
                result = .saved
            }
            results.append(result)
        }
        return results
    }
}
