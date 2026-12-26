//
//  LeaveDecisionSave.swift
//  Project Planner
//
//  RULEBOOK 1.190.0 §9 (owner 26 Dec): two managers decide the same leave request at the same moment. The first decision
//  stands. The stored request is read in the transaction that writes the decision, and the rulebook says whether it still
//  waits for it (`leaveDecisionState`). Online only (`approvals.annual_leave`): the server answers, nothing is kept for later.
//

import Foundation
@preconcurrency import FirebaseFirestore

nonisolated enum LeaveDecisionSave {
    /// `LeaveDecisionAction` in the script.
    nonisolated enum Action: String, Sendable {
        case approve, decline, approveCancellation, keepBooking
    }

    /// `LeaveDecisionState` in the script: `made` is this person's own decision, already saved.
    nonisolated enum State: String, Sendable {
        case open, made, closed
    }

    /// `LEAVE_DECISION_CLOSED_MESSAGE`.
    static var closedMessage: String {
        CanonicalBusinessEngine.constant("LEAVE_DECISION_CLOSED_MESSAGE", as: String.self)
            ?? "This request was already decided or changed by somebody else. Your decision was not saved. Look at it again."
    }

    /// The days on this person's screen (`seen`).
    static func seen(_ booking: HolidayBooking) -> [String: String] {
        ["startDayKey": booking.startDayKey, "endDayKey": booking.endDayKey, "timeSlot": booking.timeSlot.rawValue]
    }

    /// `leaveDecisionState`. `stored`: the document as the server has it now, nil when it is gone. Nil when the script did not
    /// answer: nothing may then be written.
    static func state(
        _ action: Action,
        approverUid: String,
        documentId: String,
        stored: [String: Any]?,
        seen: [String: String],
        sentBefore: Bool = false,
        timeZone: String = OrganizationRulebookContext.timeZoneIdentifier
    ) -> State? {
        let row = stored.map { data -> Any in
            let plain = FirebaseBackend.firestoreJSON(data)
            let read = CanonicalBusinessEngine.callJSON("parseHolidayDocument", arguments: [documentId, plain, timeZone])
            return read as? [String: Any] ?? plain
        }
        let input: [String: Any] = [
            "action": action.rawValue,
            "approverUid": approverUid,
            "stored": RulebookJSON.orNull(row),
            "sentBefore": sentBefore,
            "seen": seen,
        ]
        return (CanonicalBusinessEngine.callJSON("leaveDecisionState", arguments: [input]) as? String).flatMap(State.init(rawValue:))
    }

    /// The transaction may run its block again: then this press has already sent its write once.
    nonisolated final class SentBefore: @unchecked Sendable {
        var value = false
    }

    /// `write` until the server's real answer, however long it takes. An error after the decision was sent may be only its
    /// lost answer, so the request is looked up then (`look`): their own decision found on it was saved (`isMade`).
    @MainActor
    static func answered(
        write: (SentBefore) async throws -> Void,
        look: () async -> ServerCopy,
        isMade: (ServerCopy) -> Bool
    ) async throws {
        let sent = SentBefore()
        do {
            try await write(sent)
        } catch {
            guard sent.value, (error as NSError).domain != refusalDomain else { throw error }
            let copy = await look()
            guard copy.state == .found || copy.state == .missing, isMade(copy) else { throw error }
        }
    }

    /// The refusals of `write` itself: nothing was written.
    static let refusalDomain = "LeaveDecisionSave"

    /// Reads the request and writes the decision in one transaction. `fields` nil: the record is removed (an accepted
    /// cancellation). Throws `closedMessage` when somebody else was first; nothing is written then.
    static func write(
        db: Firestore,
        ref: DocumentReference,
        action: Action,
        approverUid: String,
        seen: [String: String],
        fields: RulebookJSONBox?,
        sent: SentBefore
    ) async throws {
        let timeZone = OrganizationRulebookContext.timeZoneIdentifier
        _ = try await db.runTransaction { transaction, errorPointer -> Any? in
            func refuse(_ code: Int, _ message: String) -> Any? {
                errorPointer?.pointee = NSError(domain: LeaveDecisionSave.refusalDomain, code: code, userInfo: [NSLocalizedDescriptionKey: message])
                return nil
            }
            let snapshot: DocumentSnapshot
            do {
                snapshot = try transaction.getDocument(ref)
            } catch {
                errorPointer?.pointee = error as NSError
                return nil
            }
            let answer = LeaveDecisionSave.state(
                action, approverUid: approverUid, documentId: ref.documentID, stored: snapshot.data(), seen: seen,
                sentBefore: sent.value, timeZone: timeZone
            )
            switch answer {
            case nil: return refuse(500, "Your decision was not saved. Try again.")
            case .closed?: return refuse(409, LeaveDecisionSave.closedMessage)
            case .made?: return nil
            case .open?: break
            }
            sent.value = true
            if let fields {
                transaction.updateData(fields.object, forDocument: ref)
            } else {
                transaction.deleteDocument(ref)
            }
            return nil
        }
    }
}
