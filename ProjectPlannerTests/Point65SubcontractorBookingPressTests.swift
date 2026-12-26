import XCTest
@testable import Project_Planner

/// Point 65 of the owner's list: the same press of "Confirm booking" on Schedule subcontractor is never there twice.
/// RULEBOOK 1.192.0 to 1.194.0 §1, §37.
@MainActor
final class Point65SubcontractorBookingPressTests: XCTestCase {
    /// The server as one phone meets it.
    private final class Server {
        enum Answer { case saved, none, refused(String), savedButRefused(String) }

        var isOnline = true
        /// Nil: a read gets no answer.
        var rows: [String: [String: Any]]? = [:]
        var answer = Answer.saved
        /// What this phone gave Firestore to send, in order.
        private(set) var sent: [SubcontractorBooking] = []
        private(set) var reads = 0
        private var late: [String: (Error?) -> Void] = [:]

        var io: SubcontractorBookingPress.IO {
            SubcontractorBookingPress.IO(
                isOnline: isOnline,
                stored: { _, _ in
                    self.reads += 1
                    guard let rows = self.rows else { throw URLError(.notConnectedToInternet) }
                    return Array(rows.values)
                },
                look: { id in
                    guard let rows = self.rows else { return ServerCopy(state: .unreached) }
                    if self.late[id] != nil, rows[id] == nil { return ServerCopy(state: .found, unsent: true) }
                    return ServerCopy(state: rows[id] == nil ? .missing : .found)
                },
                write: { booking, _, late in
                    self.sent.append(booking)
                    switch self.answer {
                    case .saved:
                        self.store(booking)
                        return .saved
                    case .none:
                        self.late[booking.documentId] = late
                        return .queued(BookingStore.pendingSyncMessage)
                    case .refused(let message):
                        return .refused(message)
                    case .savedButRefused(let message):
                        self.store(booking)
                        return .refused(message)
                    }
                }
            )
        }

        func store(_ booking: SubcontractorBooking) {
            rows?[booking.documentId] = [
                "id": booking.documentId,
                "subcontractorId": booking.storedSubcontractorId,
                "projectId": booking.storedProjectId,
                "dayKey": OrganizationRulebookContext.dayKey(booking.date),
                "timeSlot": booking.timeSlot.rawValue,
                "workStartTime": NSNull(),
                "workEndTime": NSNull(),
                "status": "Confirmed",
                "bookedContactIds": [String](),
                "bookedOperativeNames": [String](),
            ]
        }

        /// Firestore sends what it kept, as it does by itself once there is a signal.
        func sendKept(refusing error: Error? = nil) {
            for booking in sent {
                guard let answer = late.removeValue(forKey: booking.documentId) else { continue }
                if error == nil { store(booking) }
                answer(error)
            }
        }
    }

    private let firm = UUID()
    private let job = UUID()
    private let kept = BookingSaveResult.queued(BookingStore.pendingSyncMessage)
    private let unknown = BookingSaveResult.refused(CanonicalBusinessEngine.subcontractorBookingUnknownMessage)
    private let repeated = BookingSaveResult.refused("This sub contractor is already booked on this job at these times.")

    /// What the screen makes on every press: bookings with new ids.
    private func picked(_ days: String...) throws -> [SubcontractorBooking] {
        try days.map { day in
            SubcontractorBooking(
                subcontractorId: firm,
                projectId: job,
                date: try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: day)),
                timeSlot: .fullDay,
                bookedBy: "Project Planner",
                bookedContactIds: []
            )
        }
    }

    private func confirm(
        _ press: SubcontractorBookingPress, _ server: Server, _ days: String..., owner: String = "TEST-manager|TEST-company"
    ) async throws -> [BookingSaveResult] {
        var bookings: [SubcontractorBooking] = []
        for day in days { bookings += try picked(day) }
        return await press.save(bookings, owner: owner, names: { _ in [] }, io: server.io)
    }

    // MARK: No signal: as it was

    func testWithNoSignalTheBookingIsKeptOnThePhoneAndSentOnce() async throws {
        let press = SubcontractorBookingPress(waitSeconds: 0.5), server = Server()
        server.isOnline = false
        server.answer = .none
        server.rows = nil

        let first = try await confirm(press, server, "2026-12-22", "2026-12-23")
        XCTAssertEqual(first, [kept, kept], "Saved on this phone. Pending sync")
        XCTAssertEqual(server.reads, 0, "nothing is asked of a server that cannot be reached")
        let again = try await confirm(press, server, "2026-12-22", "2026-12-23")
        XCTAssertEqual(again, [kept, kept])
        XCTAssertEqual(server.sent.count, 2, "the same press again is not a second booking")
        XCTAssertEqual(Set(server.sent.map(\.documentId)).count, 2, "each day has an id of its own")
    }

    // MARK: With a signal: the server is read first

    func testWithASignalOnlyWhatIsNotBookedYetIsSaved() async throws {
        let press = SubcontractorBookingPress(waitSeconds: 0.5), server = Server()
        try picked("2026-12-22").forEach { server.store($0) }

        let all = try await confirm(press, server, "2026-12-22")
        XCTAssertEqual(all, [repeated])
        XCTAssertTrue(server.sent.isEmpty, "every day is there already: nothing is saved")

        let some = try await confirm(press, server, "2026-12-22", "2026-12-23")
        XCTAssertEqual(some, [.saved, .saved], "a day booked just so already is left out")
        XCTAssertEqual(server.sent.map { OrganizationRulebookContext.dayKey($0.date) }, ["2026-12-23"])

        let other = try await confirm(SubcontractorBookingPress(waitSeconds: 0.5), server, "2026-12-24")
        XCTAssertEqual(other, [.saved])
        XCTAssertEqual(server.rows?.count, 3)
    }

    func testASaveWithoutAnAnswerStaysOpenAndTheNextPressFindsIt() async throws {
        let press = SubcontractorBookingPress(waitSeconds: 0.5), server = Server()
        server.answer = .none
        let first = try await confirm(press, server, "2026-12-22")
        XCTAssertEqual(first, [unknown], "never \"saved\" and never \"not saved\"")
        let waiting = try await confirm(press, server, "2026-12-22")
        XCTAssertEqual(waiting, [unknown], "still on its way")
        XCTAssertEqual(server.sent.count, 1)

        server.sendKept()
        let next = try await confirm(press, server, "2026-12-22")
        XCTAssertEqual(next, [.saved], "its own booking is not a repeat of itself")
        XCTAssertEqual(server.sent.count, 1)
        XCTAssertEqual(server.rows?.count, 1)
    }

    func testARefusalIsCheckedOnTheServer() async throws {
        let press = SubcontractorBookingPress(waitSeconds: 0.5), server = Server()
        server.answer = .savedButRefused("Refused")
        let lost = try await confirm(press, server, "2026-12-22")
        XCTAssertEqual(lost, [.saved], "only its answer was lost")

        server.answer = .refused("Refused")
        let refused = try await confirm(press, server, "2026-12-23")
        XCTAssertEqual(refused, [.refused("Refused")])
        server.answer = .saved
        let next = try await confirm(press, server, "2026-12-23")
        XCTAssertEqual(next, [.saved])
        XCTAssertEqual(server.rows?.count, 2)
    }

    func testABookingDeletedSinceIsMadeUnderANewId() async throws {
        let press = SubcontractorBookingPress(waitSeconds: 0.5), server = Server()
        server.answer = .none
        _ = try await confirm(press, server, "2026-12-22")
        server.sendKept()
        server.rows = [:]
        server.answer = .saved
        let next = try await confirm(press, server, "2026-12-22")
        XCTAssertEqual(next, [.saved])
        XCTAssertEqual(server.sent.count, 2)
        XCTAssertNotEqual(server.sent[0].documentId, server.sent[1].documentId, "the id of a deleted booking is never used again")
    }

    // MARK: A read without an answer

    func testWithoutAnAnswerFromTheServerNothingIsSaved() async throws {
        let press = SubcontractorBookingPress(waitSeconds: 0.5), server = Server()
        server.answer = .none
        let sent = try await confirm(press, server, "2026-12-22")
        XCTAssertEqual(sent, [unknown])
        server.rows = nil
        let first = try await confirm(press, server, "2026-12-22", "2026-12-23")
        XCTAssertEqual(first, [unknown, unknown])
        XCTAssertEqual(server.sent.count, 1, "nothing is written that was not compared")

        server.rows = [:]
        server.sendKept()
        server.answer = .saved
        let next = try await confirm(press, server, "2026-12-22", "2026-12-23")
        XCTAssertEqual(next, [.saved, .saved])
        XCTAssertEqual(server.sent.count, 2, "the same press: the first day kept its id")
        XCTAssertEqual(server.rows?.count, 2)
    }

    /// The phone thinks it has a signal but the server does not answer the first press: nothing was sent, so it is not "not
    /// known yet". The words are the website's.
    func testAFirstPressTheServerNeverAnsweredSaysConnect() async throws {
        let press = SubcontractorBookingPress(waitSeconds: 0.5), server = Server()
        server.rows = nil
        let first = try await confirm(press, server, "2026-12-22", "2026-12-23")
        let connect = BookingSaveResult.refused(OfflinePolicy.onlineOnlyMessage)
        XCTAssertEqual(first, [connect, connect])
        XCTAssertNotEqual(connect, unknown)
        XCTAssertTrue(server.sent.isEmpty)

        server.rows = [:]
        let next = try await confirm(press, server, "2026-12-22", "2026-12-23")
        XCTAssertEqual(next, [.saved, .saved])
        XCTAssertEqual(server.sent.count, 2)
    }

    // MARK: A kept booking is sent later

    func testAKeptBookingIsSentLaterAsItWas() async throws {
        let press = SubcontractorBookingPress(waitSeconds: 0.5), server = Server()
        server.isOnline = false
        server.answer = .none
        _ = try await confirm(press, server, "2026-12-22")

        // The signal is back, and the same press comes before Firestore has sent it.
        server.isOnline = true
        let early = try await confirm(press, server, "2026-12-22")
        XCTAssertEqual(early, [unknown])
        XCTAssertEqual(server.sent.count, 1)
        server.sendKept()
        XCTAssertEqual(server.rows?.count, 1, "sent by itself, once")
        let after = try await confirm(press, server, "2026-12-22")
        XCTAssertEqual(after, [.saved])
        XCTAssertEqual(server.sent.count, 1)
    }

    func testOnceAKeptBookingIsSentTheNextPressIsAnotherBooking() async throws {
        let press = SubcontractorBookingPress(waitSeconds: 0.5), server = Server()
        server.isOnline = false
        server.answer = .none
        _ = try await confirm(press, server, "2026-12-22")
        server.sendKept()
        server.isOnline = true
        let next = try await confirm(press, server, "2026-12-22")
        XCTAssertEqual(next, [repeated], "told it was kept, and it is there: booked just so already")
        XCTAssertEqual(server.sent.count, 1)
    }

    func testAnotherPersonOrCompanyHasPressesOfItsOwn() async throws {
        let press = SubcontractorBookingPress(waitSeconds: 0.5), server = Server()
        server.isOnline = false
        server.answer = .none
        _ = try await confirm(press, server, "2026-12-22")
        _ = try await confirm(press, server, "2026-12-22", owner: "TEST-manager|TEST-other-company")
        XCTAssertEqual(Set(server.sent.map(\.documentId)).count, 2)
    }

    // MARK: The screen

    func testNotKnownYetIsSaidAloneAndNeverAsAFailure() throws {
        let sentence = CanonicalBusinessEngine.subcontractorBookingUnknownMessage
        let day = try XCTUnwrap(OrganizationRulebookContext.date(fromDayKey: "2026-12-22"))
        XCTAssertEqual(ScheduleSubcontractorView.notSavedMessage(results: [.saved, unknown], savedDays: [day]), sentence)
        XCTAssertEqual(ScheduleSubcontractorView.notSavedTitle(sentence), "Schedule subcontractor")
        XCTAssertEqual(ScheduleSubcontractorView.notSavedTitle("Refused"), "Booking not saved")
    }
}
