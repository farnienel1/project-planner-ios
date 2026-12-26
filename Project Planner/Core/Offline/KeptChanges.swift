//
//  KeptChanges.swift
//  Project Planner
//
//  RULEBOOK 1.190.0 §2 "Signed out by the app" (web `lib/canonical/keptChanges.ts`). When the app itself signs somebody
//  out (a locked company, an expired session) the changes still waiting on this phone stay for that person and that
//  company. `waitingChangesPlan` says what is kept, sent, removed or not sent any more; `keptChangeDecision` is asked
//  before a kept change is sent, so it never goes over something newer without a word. Swift only maps inputs.
//

import Foundation
import FirebaseAuth
import FirebaseFirestore

/// What `waitingChangesPlan` answers for the changes on this phone, by entry id.
nonisolated struct RulebookWaitingChangesPlan: Equatable, Sendable {
    var send: Set<String> = []
    var keep: Set<String> = []
    var remove: Set<String> = []
    /// id → `waitedTooLong` or `leftCompany`.
    var notSent: [String: String] = [:]
}

/// What the phone last had for the fields a kept change writes.
nonisolated enum KeptChangeBefore {
    /// The change makes a new record.
    case newRecord
    /// Not stored with the change (`keptChangeDecision`: sent only when it is on the server already).
    case unknown
    case known([String: Any])
}

extension CanonicalBusinessEngine {
    /// RULEBOOK 1.190.0 `waitingChangesPlan({ moment, items, userId, organizationId, memberOrganizationIds, nowMs })`.
    /// `moment`: `signedOutByApp`, `signedOutByPerson` or `signedIn`. The app never knows for certain that it read every
    /// company of a person, so it gives no list (`memberOrganizationIds` null: no company counts as left). Nil when the
    /// script did not answer.
    nonisolated static func waitingChangesPlan(
        moment: String,
        items: [[String: Any]],
        userId: String,
        organizationId: String?,
        nowMs: Double
    ) -> RulebookWaitingChangesPlan? {
        let input: [String: Any] = [
            "moment": moment,
            "items": items,
            "userId": userId,
            "organizationId": organizationId ?? NSNull(),
            "memberOrganizationIds": NSNull(),
            "nowMs": nowMs,
        ]
        guard JSONSerialization.isValidJSONObject([input]),
              let row = callJSON("waitingChangesPlan", arguments: [input]) as? [String: Any],
              let send = row["send"] as? [String],
              let keep = row["keep"] as? [String],
              let remove = row["remove"] as? [String],
              let notSent = row["notSent"] as? [[String: Any]] else { return nil }
        var reasons: [String: String] = [:]
        for item in notSent {
            if let id = item["id"] as? String { reasons[id] = item["reason"] as? String ?? "waitedTooLong" }
        }
        return RulebookWaitingChangesPlan(send: Set(send), keep: Set(keep), remove: Set(remove), notSent: reasons)
    }

    /// RULEBOOK 1.190.0 `waitingChangesKeptText(count)`: said under the reason of the sign-out. Nil for none.
    nonisolated static func waitingChangesKeptText(count: Int) -> String? {
        guard count > 0 else { return nil }
        return callJSON("waitingChangesKeptText", arguments: [count]) as? String
    }

    /// RULEBOOK 1.190.0 `keptChangeDecision({ before, after, live, tombstoned })`: `send`, `alreadySaved`,
    /// `refuseChanged` or `gone`. Nil when the script did not answer (nothing is sent; it is tried again).
    nonisolated static func keptChangeDecision(
        before: KeptChangeBefore,
        after: [String: Any],
        live: [String: Any]?,
        tombstoned: Bool
    ) -> String? {
        var input: [String: Any] = [
            "after": after,
            "live": live ?? NSNull(),
            "tombstoned": tombstoned,
        ]
        switch before {
        case .newRecord: input["before"] = NSNull()
        case .unknown: break
        case .known(let values): input["before"] = values
        }
        guard JSONSerialization.isValidJSONObject([input]) else { return nil }
        return callJSON("keptChangeDecision", arguments: [input]) as? String
    }
}

/// The fields a kept change is compared by. Times are whole milliseconds and an empty text is no value, so a stored
/// spelling never reads as somebody's change.
nonisolated enum KeptChangeFields {
    static func value(_ raw: Any?) -> Any {
        switch raw {
        case nil: return NSNull()
        case let stamp as Timestamp: return (stamp.dateValue().timeIntervalSince1970 * 1000).rounded()
        case let date as Date: return (date.timeIntervalSince1970 * 1000).rounded()
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? NSNull() : trimmed
        case .some(let other): return FirebaseBackend.firestoreJSON(other)
        }
    }

    /// `fields` of `values`, a missing one as null.
    static func pick(_ values: [String: Any], fields: Set<String>) -> [String: Any] {
        var out: [String: Any] = [:]
        for field in fields { out[field] = value(values[field]) }
        return out
    }

    /// The stored value at a dotted path (`notificationPreferences.materials`).
    static func stored(_ data: [String: Any], path: String) -> Any? {
        var current: Any? = data
        for part in path.split(separator: ".").map(String.init) {
            current = (current as? [String: Any])?[part]
        }
        return current
    }
}

/// A kept change that was not sent: it is on the server already, or it goes on "Not synced".
enum KeptChangeOutcome: Error {
    case alreadySaved
    /// `reason`: `changed` or `missing` (`offlineSyncResultRows`); `live` the server's copy of a booking.
    case refused(reason: String, live: OfflineSyncSummaryBooking?, liveRead: Bool)
}

/// The server's copy could not be judged yet. Not a refusal: the change stays queued.
struct KeptChangeNotDecided: LocalizedError {
    var errorDescription: String? { "Could not check this change yet. It will be tried again." }
}

extension FirebaseBackend {
    /// The server's copy of the document a kept change writes, and whether that booking was deleted (its tombstone).
    /// Nil when this account may not read it: the security rules then decide on the write itself.
    func keptChangeLive(documentPath: String, tombstonePath: String?) async throws -> (data: [String: Any]?, tombstoned: Bool)? {
        let snapshot: DocumentSnapshot
        do {
            snapshot = try await db.document(documentPath).getDocument(source: .server)
        } catch {
            if BookingWritePatch.firestoreErrorCode(error) == 7 { return nil }
            throw error
        }
        var tombstoned = false
        if let tombstonePath {
            tombstoned = (try? await db.document(tombstonePath).getDocument(source: .server))?.exists ?? false
        }
        return (data: snapshot.exists ? snapshot.data() : nil, tombstoned: tombstoned)
    }
}

extension OfflineSyncCoordinator {
    /// Back in the app, or in another company: this person's kept changes for the open company go back in the queue;
    /// what waited too long goes on "Not synced". Anybody else's stay where they are.
    static func takeBackKeptChanges(firebaseBackend: FirebaseBackend, outbox: OfflineOutboxStore? = nil) async {
        let outbox = outbox ?? OfflineOutboxStore.shared
        guard !outbox.kept.isEmpty,
              let userId = firebaseBackend.currentUser?.uid, !userId.isEmpty,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId, !organizationId.isEmpty else { return }
        let notSent = outbox.takeBackKept(userId: userId, organizationId: organizationId)
        guard !notSent.isEmpty else { return }
        for item in notSent {
            recordNotSynced(entry: item.entry, reason: item.reason, live: nil, liveRead: false)
            NotificationCenter.default.post(name: .offlineOutboxEntryRefused, object: nil, userInfo: [
                "operation": item.entry.operation.rawValue,
                "entityId": item.entry.entityId,
                "organizationId": item.entry.organizationId,
            ])
        }
        await OfflineSyncResultStore.shared.announceNew()
    }

    /// One row on "Not synced" for a kept change that was not sent.
    static func recordNotSynced(entry: OfflineOutboxEntry, reason: String, live: OfflineSyncSummaryBooking?, liveRead: Bool) {
        let shown = notSyncedSummary(entry)
        OfflineSyncResultStore.shared.record(OfflineSyncResultRecord(
            id: entry.id.uuidString,
            organizationId: entry.organizationId,
            userId: entry.userId,
            kind: shown.kind,
            reason: reason,
            attempted: shown.attempted,
            replaced: shown.replaced,
            live: live,
            liveRead: liveRead,
            atMs: Date().timeIntervalSince1970 * 1000
        ))
    }

    /// What the person had tried, for `offlineSyncResultRows`. Anything that is not a booking is named by the sync
    /// list's own title ("Annual leave request").
    static func notSyncedSummary(
        _ entry: OfflineOutboxEntry
    ) -> (kind: String, attempted: OfflineSyncSummaryBooking?, replaced: [OfflineSyncSummaryBooking]) {
        let decoder = JSONDecoder()
        switch entry.operation {
        case .saveBooking:
            let payload = try? decoder.decode(OfflineSaveBookingPayload.self, from: entry.payload)
            return (payload.map { $0.changedFields == nil } == true ? "create" : "edit", payload.map { OfflineSyncSummary.booking($0.booking) }, [])
        case .saveManagerSiteBooking:
            let payload = try? decoder.decode(OfflineSaveManagerSiteBookingPayload.self, from: entry.payload)
            return (payload.map { $0.changedFields == nil } == true ? "create" : "edit", payload.map { OfflineSyncSummary.booking($0.booking) }, [])
        case .deleteBooking, .deleteManagerSiteBooking:
            let payload = try? decoder.decode(OfflineDeleteBookingPayload.self, from: entry.payload)
            let booking = payload?.labourBooking.map { OfflineSyncSummary.booking($0) }
                ?? payload?.managerBooking.map { OfflineSyncSummary.booking($0) }
            return ("delete", booking, [])
        case .replaceBooking:
            let payload = try? decoder.decode(OfflineReplaceBookingPayload.self, from: entry.payload)
            let booking = payload?.labourBooking.map { OfflineSyncSummary.booking($0) }
                ?? payload?.managerBooking.map { OfflineSyncSummary.booking($0) }
            let replaced = (payload?.replaced ?? []).compactMap { row in
                row.labourBooking.map { OfflineSyncSummary.booking($0) } ?? row.managerBooking.map { OfflineSyncSummary.booking($0) }
            }
            return ("replace", booking, replaced)
        case .saveAnnualLeaveRequest:
            var shown = OfflineSyncSummaryBooking(place: entry.displayTitle)
            if let payload = try? decoder.decode(OfflinePartialUpdatePayload.self, from: entry.payload),
               case .date(let start)? = payload.fields["startDate"] {
                shown.dayKey = OrganizationRulebookContext.dayKey(start)
            }
            return ("edit", shown, [])
        default:
            return ("edit", OfflineSyncSummaryBooking(place: entry.displayTitle), [])
        }
    }

    /// Asks `keptChangeDecision` before a kept edit or new record is sent. Returns when it may be sent. A queued delete
    /// and a queued Replace have their own checks; a material email is not a stored record.
    static func checkKeptChange(entry: OfflineOutboxEntry, firebaseBackend: FirebaseBackend) async throws {
        let decoder = JSONDecoder()
        let organizationId = normalizedOrganizationId(entry.organizationId)
        switch entry.operation {
        case .saveBooking:
            let payload = try decoder.decode(OfflineSaveBookingPayload.self, from: entry.payload)
            let documentId = payload.booking.documentKey
            guard let read = try await firebaseBackend.keptChangeLive(
                documentPath: "organizations/\(organizationId)/bookings/\(documentId)",
                tombstonePath: CanonicalBusinessEngine.bookingTombstonePath(organizationId: organizationId, bookingId: documentId)
            ) else { return }
            let decision = keptLabourDecision(payload, live: read.data, tombstoned: read.tombstoned)
            try apply(decision, live: read.data.map { OfflineSyncSummary.stored($0, collection: "bookings") })
        case .saveManagerSiteBooking:
            let payload = try decoder.decode(OfflineSaveManagerSiteBookingPayload.self, from: entry.payload)
            let documentId = payload.booking.documentKey
            guard let read = try await firebaseBackend.keptChangeLive(
                documentPath: "organizations/\(organizationId)/managerSiteBookings/\(documentId)",
                tombstonePath: CanonicalBusinessEngine.bookingTombstonePath(organizationId: organizationId, bookingId: documentId)
            ) else { return }
            let decision = keptManagerDecision(payload, live: read.data, tombstoned: read.tombstoned)
            try apply(decision, live: read.data.map { OfflineSyncSummary.stored($0, collection: "managerSiteBookings") })
        case .saveAnnualLeaveRequest, .saveOwnProfileFields, .saveOwnNotificationToggles:
            let payload = try decoder.decode(OfflinePartialUpdatePayload.self, from: entry.payload)
            guard let read = try await firebaseBackend.keptChangeLive(documentPath: payload.documentPath, tombstonePath: nil) else { return }
            try apply(keptPartialUpdateDecision(payload, operation: entry.operation, live: read.data), live: nil)
        default:
            return
        }
    }

    private static func apply(_ decision: String?, live: OfflineSyncSummaryBooking?) throws {
        switch decision {
        case "send": return
        case "alreadySaved": throw KeptChangeOutcome.alreadySaved
        case "refuseChanged": throw KeptChangeOutcome.refused(reason: "changed", live: live, liveRead: live != nil)
        case "gone": throw KeptChangeOutcome.refused(reason: "missing", live: nil, liveRead: false)
        default: throw KeptChangeNotDecided()
        }
    }

    /// `keptChangeDecision` for a labour booking. The server's copy is read by the same reader as every booking, so a
    /// slot or status stored in another spelling is not somebody's change.
    static func keptLabourDecision(_ payload: OfflineSaveBookingPayload, live: [String: Any]?, tombstoned: Bool) -> String? {
        // The hours are asked about as they are sent: slot, start, finish and break together.
        guard let changed = payload.changedFields.map({ BookingWritePatch.labourWriteFields(Set($0)) }) else {
            // A new booking: only whether it is there already counts.
            let found: [String: Any]? = live == nil ? nil : [:]
            return CanonicalBusinessEngine.keptChangeDecision(
                before: .newRecord, after: [:], live: found, tombstoned: tombstoned
            )
        }
        func values(_ booking: Booking) -> [String: Any] {
            KeptChangeFields.pick(BookingWritePatch.labourValues(booking, deletesClearedFields: false), fields: changed)
        }
        var liveFields: [String: Any]?
        if let live {
            let row: [[String: Any]] = [["id": payload.booking.documentKey, "data": FirebaseBackend.firestoreJSON(live)]]
            if let booking = CanonicalBusinessEngine.parseBookingDocuments(row)?.compactMap(FirebaseBackend.booking(fromCanonical:)).first {
                liveFields = values(booking)
            } else {
                liveFields = KeptChangeFields.pick(live, fields: changed)
            }
        }
        return CanonicalBusinessEngine.keptChangeDecision(
            before: payload.previousBooking.map { KeptChangeBefore.known(values($0)) } ?? KeptChangeBefore.unknown,
            after: values(payload.booking),
            live: liveFields,
            tombstoned: tombstoned
        )
    }

    /// `keptChangeDecision` for a manager schedule booking.
    static func keptManagerDecision(
        _ payload: OfflineSaveManagerSiteBookingPayload, live: [String: Any]?, tombstoned: Bool
    ) -> String? {
        // Asked about as it is sent: slot, start, finish and break together, and the place with its id and name.
        // `jobCollection` only follows from the job, and an older booking has none: never somebody's change by itself.
        guard let changed = payload.changedFields.map({
            BookingWritePatch.managerWriteFields(Set($0)).subtracting(["jobCollection"])
        }) else {
            // A new booking: only whether it is there already counts.
            let found: [String: Any]? = live == nil ? nil : [:]
            return CanonicalBusinessEngine.keptChangeDecision(
                before: .newRecord, after: [:], live: found, tombstoned: tombstoned
            )
        }
        func values(_ booking: ManagerSiteBooking) -> [String: Any] {
            KeptChangeFields.pick(BookingWritePatch.managerValues(booking, deletesClearedFields: false), fields: changed)
        }
        var liveFields: [String: Any]?
        if var stored = live {
            if let slot = (stored["timeSlot"] as? String).flatMap({ ManagerTimeSlot.fromStored($0) }) { stored["timeSlot"] = slot.rawValue }
            if stored["isBreakRemoved"] == nil { stored["isBreakRemoved"] = false }
            // A place stored without its kind, or in another spelling, as the reader of every booking reads it.
            let row: [[String: Any]] = [["id": payload.booking.documentKey, "data": FirebaseBackend.firestoreJSON(stored)]]
            if let read = CanonicalBusinessEngine.parseManagerSiteBookingDocuments(row)?.first { stored["locationType"] = read.locationType }
            liveFields = KeptChangeFields.pick(stored, fields: changed)
        }
        return CanonicalBusinessEngine.keptChangeDecision(
            before: payload.previousBooking.map { KeptChangeBefore.known(values($0)) } ?? KeptChangeBefore.unknown,
            after: values(payload.booking),
            live: liveFields,
            tombstoned: tombstoned
        )
    }

    /// `keptChangeDecision` for a leave request, the person's own profile or their notification switches.
    static func keptPartialUpdateDecision(
        _ payload: OfflinePartialUpdatePayload, operation: OfflineOutboxEntry.Operation, live: [String: Any]?
    ) -> String? {
        // Who saved it and when are stamps of the save, not what the person changed: a server time is never the same
        // twice, and the phone never had the other.
        let fields = payload.fields.filter { $0.value != .serverTimestamp && $0.key != "updatedByUserId" }
        var after: [String: Any] = [:]
        var liveFields: [String: Any] = [:]
        for (path, value) in fields {
            after[path] = KeptChangeFields.value(value.firestoreValue)
            if let live { liveFields[path] = KeptChangeFields.value(KeptChangeFields.stored(live, path: path)) }
        }
        let before: KeptChangeBefore
        if payload.isCreate, operation == .saveAnnualLeaveRequest || live == nil {
            // A new request; or the person's own tax numbers, sent as a whole document, when there is none yet.
            before = .newRecord
        } else if let known = payload.before {
            before = .known(known.mapValues { KeptChangeFields.value($0.firestoreValue) })
        } else {
            before = .unknown
        }
        return CanonicalBusinessEngine.keptChangeDecision(
            before: before,
            after: after,
            live: live == nil ? nil : liveFields,
            tombstoned: false
        )
    }
}
