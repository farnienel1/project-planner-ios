//
//  SubcontractorBookingPress.swift
//  Project Planner
//
//  Owner list point 65 (RULEBOOK 1.192.0 to 1.194.0 §1, §37): one press of "Confirm booking" on Schedule subcontractor. Each
//  picked day gets one id, kept until its answer is known, so the same press again is never a second booking. With a signal
//  the firm's bookings of those days are read from the server first and `subcontractorBookingSavePlan` says what is left to
//  write. With no signal the booking is kept on this phone and sent later, as before. In memory: the app opened again
//  starts with new ids. Web `lib/subcontractors/subcontractorBookingSave.ts`.
//

import Foundation
import FirebaseFirestore

@MainActor
final class SubcontractorBookingPress {
    /// The server reads and writes of a press, so a test can answer them.
    struct IO {
        /// Whether the phone has a signal.
        var isOnline: Bool
        /// The stored bookings from one moment up to another, from the server, as `subcontractorBookingSavePlan` reads them.
        var stored: (_ from: Date, _ to: Date) async throws -> [[String: Any]]
        /// The server's copy of one booking.
        var look: (_ documentId: String) async -> ServerCopy
        /// Creates a booking. `late` gets the answer that came after the wait (nil: saved).
        var write: (_ booking: SubcontractorBooking, _ waitSeconds: Double, _ late: @escaping @MainActor (Error?) -> Void) async -> BookingSaveResult
    }

    private enum Write {
        case notSent, onItsWay, saved, refused(String)
    }

    /// One picked day: the id of its booking, and how the write of it went.
    private final class OpenDay {
        var id = UUID()
        var write = Write.notSent
        /// The person was told it is kept on this phone: nothing is left to say once the server has answered.
        var toldPending = false
        var waiting: [CheckedContinuation<Void, Never>] = []

        var isOnItsWay: Bool {
            if case .onItsWay = write { return true }
            return false
        }

        /// An earlier try gave it to Firestore: it may be on the server.
        var wasSent: Bool {
            if case .notSent = write { return false }
            return true
        }

        func settle(_ outcome: Write) {
            write = outcome
            waiting.forEach { $0.resume() }
            waiting = []
        }

        /// The write is over and its booking is not on the server: the id of a deleted booking is never used again (§1).
        func startAgain() {
            id = UUID()
            write = .notSent
        }
    }

    private struct Row {
        let key: String
        let day: OpenDay
        let typed: SubcontractorBooking

        var booking: SubcontractorBooking { typed.withId(day.id) }
        var documentId: String { day.id.uuidString }
    }

    private let waitSeconds: Double
    private var openDays: [String: OpenDay] = [:]

    init(waitSeconds: Double = FirestoreWriteAck.defaultTimeoutSeconds) {
        self.waitSeconds = waitSeconds
    }

    /// The outcome of each new booking, in the order given. `owner`: who is signed in, and the open company. `names`: the
    /// names of the firm's people picked on a booking.
    func save(
        _ bookings: [SubcontractorBooking], owner: String, names: (SubcontractorBooking) -> [String], io: IO
    ) async -> [BookingSaveResult] {
        let press = bookings.map { booking -> Row in
            let key = Self.key(booking, owner: owner)
            let day = openDays[key] ?? OpenDay()
            openDays[key] = day
            return Row(key: key, day: day, typed: booking)
        }
        guard io.isOnline else { return await keepOnThisPhone(press, io: io) }
        return await saveWithSignal(press, names: names, io: io)
    }

    // MARK: No signal

    /// As it was: Firestore keeps the booking on this phone and sends it later. A day that is still on its way is not given
    /// to it a second time.
    private func keepOnThisPhone(_ press: [Row], io: IO) async -> [BookingSaveResult] {
        var results: [BookingSaveResult] = []
        var wait = waitSeconds
        for row in press {
            var refusal: String?
            switch row.day.write {
            case .notSent, .refused:
                // A refusal whose answer nobody could check may have been saved after all: the same id, so never twice.
                refusal = await send(row, waitSeconds: wait, io: io)
            case .onItsWay, .saved: break
            }
            if let refusal {
                forget(row)
                results.append(.refused(refusal))
            } else if row.day.isOnItsWay {
                // The whole wait once only, as for a labour booking.
                wait = min(wait, BookingWriteSession.afterTimeoutWaitSeconds)
                row.day.toldPending = true
                results.append(.queued(BookingStore.pendingSyncMessage))
            } else {
                forget(row)
                results.append(.saved)
            }
        }
        return results
    }

    // MARK: With a signal

    private func saveWithSignal(
        _ press: [Row], names: (SubcontractorBooking) -> [String], io: IO
    ) async -> [BookingSaveResult] {
        func all(_ message: String) -> [BookingSaveResult] { press.map { _ in .refused(message) } }
        let unknown = CanonicalBusinessEngine.subcontractorBookingUnknownMessage
        let days = press.map(\.typed.date)
        guard let first = days.min(), let last = days.max() else { return [] }

        var existing: [[String: Any]]
        do {
            // A day either side: a booking stored at another time zone's midnight still counts on its own day.
            existing = try await BoundedWait.run(seconds: waitSeconds) {
                try await io.stored(first.addingTimeInterval(-86_400), last.addingTimeInterval(2 * 86_400))
            }
        } catch {
            if FirebaseBackend.isPermissionDenied(error) { return all(error.localizedDescription) }
            // Nothing is sent without the server's copy. Only what an earlier try sent may be saved (web
            // `saveSubcontractorBookings`).
            return all(press.contains { $0.day.wasSent } ? unknown : OfflinePolicy.onlineOnlyMessage)
        }
        // 1.193.0: what an earlier try sent is asked for by its id too. A colleague may have moved it to another day since: it
        // is saved, and never written again.
        for row in press {
            guard row.day.wasSent else { continue }
            let copy = await io.look(row.documentId)
            switch copy.state {
            case .unreached:
                return all(unknown)
            case .found:
                // The server has it, whatever became of the answer to this phone.
                if !copy.unsent { row.day.settle(.saved) }
                existing.append([
                    "id": row.documentId, "subcontractorId": NSNull(), "projectId": NSNull(), "dayKey": "", "timeSlot": NSNull(),
                ])
            case .missing, .refused:
                // 1.194.0: over, and not there. Still on its way: its own answer is waited for.
                if !row.day.isOnItsWay { row.day.startAgain() }
            }
        }
        guard let plan = CanonicalBusinessEngine.subcontractorBookingSavePlan(
            requests: press.map { Self.request($0.booking, names: names($0.typed)) }, existing: existing
        ) else {
            return all(CanonicalWriteUnavailableError(function: "subcontractorBookingSavePlan").localizedDescription)
        }
        if let message = plan.message {
            press.forEach { forget($0) }
            return all(message)
        }

        var results: [BookingSaveResult] = []
        var wait = waitSeconds
        for row in press {
            // Booked just so already: left out, as for the people.
            var result = BookingSaveResult.saved
            if !plan.skipSame.contains(row.documentId) {
                var refusal: String?
                if row.day.isOnItsWay {
                    refusal = await answer(of: row.day, seconds: wait)
                } else if plan.create.contains(row.documentId) {
                    refusal = await send(row, waitSeconds: wait, io: io)
                }
                if row.day.isOnItsWay {
                    wait = min(wait, BookingWriteSession.afterTimeoutWaitSeconds)
                    row.day.toldPending = false
                    result = .refused(unknown)
                } else if let refusal {
                    // Firestore sends a write again when its answer was lost, so a refusal alone is not "not saved" (§1).
                    switch CanonicalBusinessEngine.newRecordSaveOutcome(sent: [:], read: await io.look(row.documentId)) {
                    case .saved, .otherSaved: break
                    case .notSaved: result = .refused(refusal)
                    case .unknown: result = .refused(unknown)
                    }
                }
            }
            if result != .refused(unknown) { forget(row) }
            results.append(result)
        }
        return results
    }

    // MARK: One day

    /// Why it was refused; nil when it is saved, or still on its way (`isOnItsWay`).
    private func send(_ row: Row, waitSeconds: Double, io: IO) async -> String? {
        row.day.write = .onItsWay
        let result = await io.write(row.booking, waitSeconds) { [weak self] error in
            row.day.settle(error.map { .refused($0.localizedDescription) } ?? .saved)
            if row.day.toldPending { self?.forget(row) }
        }
        switch result {
        case .saved: row.day.settle(.saved)
        case .refused(let message): row.day.settle(.refused(message))
        case .queued, .alreadySaving: break
        }
        return Self.refusal(of: row.day)
    }

    /// Waits for the answer to an earlier try that is still on its way.
    private func answer(of day: OpenDay, seconds: Double) async -> String? {
        try? await BoundedWait.run(seconds: seconds) {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if day.isOnItsWay { day.waiting.append(continuation) } else { continuation.resume() }
            }
        }
        return Self.refusal(of: day)
    }

    private static func refusal(of day: OpenDay) -> String? {
        if case .refused(let message) = day.write { return message }
        return nil
    }

    private func forget(_ row: Row) {
        if openDays[row.key] === row.day { openDays[row.key] = nil }
    }

    /// The same firm, job, day, hours and people, picked by the same person in the same company: the same press again.
    private static func key(_ booking: SubcontractorBooking, owner: String) -> String {
        ([
            owner, booking.storedSubcontractorId, booking.storedProjectId, String(booking.date.timeIntervalSince1970),
            booking.timeSlot.rawValue, booking.workStartTime ?? "", booking.workEndTime ?? "",
        ] + booking.storedContactIds.sorted()).joined(separator: "|")
    }

    private static func request(_ booking: SubcontractorBooking, names: [String]) -> [String: Any] {
        [
            "id": booking.documentId,
            "subcontractorId": booking.storedSubcontractorId,
            "projectId": booking.storedProjectId,
            "dayKey": OrganizationRulebookContext.dayKey(booking.date),
            "timeSlot": booking.timeSlot.rawValue,
            "workStartTime": RulebookJSON.orNull(booking.workStartTime),
            "workEndTime": RulebookJSON.orNull(booking.workEndTime),
            "bookedContactIds": booking.storedContactIds,
            "bookedOperativeNames": names,
        ]
    }
}

private extension SubcontractorBooking {
    /// This new booking under another id.
    func withId(_ id: UUID) -> SubcontractorBooking {
        var copy = SubcontractorBooking(
            id: id, subcontractorId: subcontractorId, projectId: projectId, date: date, timeSlot: timeSlot,
            workStartTime: workStartTime, workEndTime: workEndTime, isBreakRemoved: isBreakRemoved, bookedBy: bookedBy,
            status: status, bookedContactIds: bookedContactIds, createdAt: createdAt, updatedAt: updatedAt
        )
        copy.subcontractorKey = subcontractorKey
        copy.projectKey = projectKey
        copy.bookedContactKeys = bookedContactKeys
        copy.storedOperativeNames = storedOperativeNames
        return copy
    }
}

extension CanonicalBusinessEngine {
    /// `subcontractorBookingSavePlan({ requests, existing })`: the ids to write, the ids of days that are an exact repeat of
    /// another booking, and what is said when every day is one. Nil when the script did not answer.
    nonisolated static func subcontractorBookingSavePlan(
        requests: [[String: Any]], existing: [[String: Any]]
    ) -> (create: [String], skipSame: [String], message: String?)? {
        let input: [String: Any] = ["requests": requests, "existing": existing]
        guard let plan = callJSON("subcontractorBookingSavePlan", arguments: [input]) as? [String: Any],
              let create = plan["create"] as? [String], let skipSame = plan["skipSame"] as? [String] else { return nil }
        return (create, skipSame, plan["message"] as? String)
    }

    nonisolated static var subcontractorBookingUnknownMessage: String {
        constant("SUBCONTRACTOR_BOOKING_UNKNOWN_MESSAGE", as: String.self)
            ?? "It is not known yet whether this booking was saved. Check your connection, then confirm it again: the same booking is never made twice."
    }
}

extension FirebaseBackend {
    /// `SubcontractorBookingPress.IO` against the server, for the open company. `write` as `SubcontractorStore.saveBooking`.
    func subcontractorBookingPressIO(
        organizationId: String,
        isOnline: Bool,
        write: @escaping (SubcontractorBooking, Double, @escaping @MainActor (Error?) -> Void) async -> BookingSaveResult
    ) -> SubcontractorBookingPress.IO {
        let bookings = db.collection("organizations").document(organizationId).collection("subcontractorBookings")
        return SubcontractorBookingPress.IO(
            isOnline: isOnline,
            stored: { from, to in
                let read = try await bookings
                    .whereField("date", isGreaterThanOrEqualTo: Timestamp(date: from))
                    .whereField("date", isLessThan: Timestamp(date: to))
                    .getDocuments(source: .server)
                return read.documents.compactMap {
                    CanonicalBusinessEngine.parseSubcontractorBookingDocument(documentId: $0.documentID, data: $0.data())?.raw
                }
            },
            look: { id in await ServerCopy.of { try await bookings.document(id).getDocument(source: .server) } },
            write: write
        )
    }
}
