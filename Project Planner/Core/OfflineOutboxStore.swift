//
//  OfflineOutboxStore.swift
//  Project Planner
//
//  Persistent outbox for offline writes — survives app restarts.
//

import Foundation
import Combine
import FirebaseAuth

// MARK: - Operation payloads

struct OfflineSaveBookingPayload: Codable {
    let booking: Booking
    /// Stored fields this queued edit changed (`BookingWritePatch.labourFieldNames`). Nil means a
    /// create: the whole booking is written. Entries queued before this field existed decode as nil.
    var changedFields: [String]? = nil
    /// RULEBOOK 1.33.0: `bookingDeleteFingerprint` of the booking as last synced, before this queued edit. A later
    /// offline delete stores it (never the fingerprint of the unsynced edit). Nil for a create and older entries.
    var baselineFingerprint: String? = nil
    /// RULEBOOK 1.33.0 §25 reopen: the booking as last synced, before the first queued edit, so the replay can tell the
    /// PAYE person their overtime line reopened (`overtimeLineReopened`). Nil for a create and older entries.
    var previousBooking: Booking? = nil
}

/// A queued delete of a labour (`deleteBooking`) or manager schedule (`deleteManagerSiteBooking`) booking.
/// RULEBOOK 1.33.0 (owner decision 4 Nov "Offline delete on iOS"): it replays with its tombstone through
/// `offlineDeleteReplayDecision`. Every field after `bookingId` is optional, so an item queued by an older build
/// (`{ bookingId }` or `{ bookingId, documentId }`) still decodes (Q-G1: convert, no user action).
struct OfflineDeleteBookingPayload: Codable {
    let bookingId: UUID
    /// Firestore document id when it is not `bookingId.uuidString` (a lower-case or non-UUID id kept as stored).
    var documentId: String? = nil
    /// `bookings` or `managerSiteBookings`; nil in older items (the entry's operation says which).
    var collection: String? = nil
    /// `bookingDeleteFingerprint` of the booking as last synced from the server; nil in older items.
    var fingerprint: String? = nil
    /// The booking as it was, put back on Undo or when the replay is refused.
    var labourBooking: Booking? = nil
    var managerBooking: ManagerSiteBooking? = nil
    /// RULEBOOK 1.138.1 §13: false when this delete is not a cancellation (`BookingCancelledNoticeHold`). Nil (every
    /// other item, older ones included): "Booking cancelled" is sent once the replay deletes it.
    var sendsCancelledNotice: Bool? = nil
}

/// RULEBOOK 1.86.0 §2 / §5: one booking a queued offline Replace removes.
struct OfflineReplacedBooking: Codable, Equatable {
    /// `bookings` or `managerSiteBookings`.
    let collection: String
    /// The Firestore document id as stored (a lower-case or non-UUID id kept as it is).
    let documentId: String
    let bookingId: UUID
    /// `bookingDeleteFingerprint` of the booking as last synced from the server (a queued edit's baseline).
    var fingerprint: String
    /// Its own create was still queued on this phone when Replace was chosen: never sent (`offlineReplaceReplayDecision`
    /// `dropLocal`); put back as a queued create if the Replace is undone or refused.
    var createdOffline: Bool = false
    /// The fields of a queued edit of this booking that the Replace took out of the queue (nil: none). Queued again,
    /// with `fingerprint` as its baseline, if the Replace is undone or refused, so the edit is not lost.
    var queuedEditFields: [String]? = nil
    /// The booking as last synced before that queued edit (`previousBooking`), so the requeued edit keeps the §25
    /// overtime reopen notice.
    var queuedEditPreviousLabour: Booking? = nil
    var queuedEditPreviousManager: ManagerSiteBooking? = nil
    /// The booking as it was, put back on Undo or when the replay is refused.
    var labourBooking: Booking? = nil
    var managerBooking: ManagerSiteBooking? = nil
}

/// RULEBOOK 1.86.0 §2 / §5 (owner decision 24 Nov): a Replace chosen offline — the new booking (a create) and each
/// replaced booking's delete with its tombstone, replayed as ONE transaction through `offlineReplaceReplayDecision`.
/// Exactly one of `labourBooking` / `managerBooking` is the new booking.
struct OfflineReplaceBookingPayload: Codable {
    var labourBooking: Booking? = nil
    var managerBooking: ManagerSiteBooking? = nil
    var replaced: [OfflineReplacedBooking]

    /// `bookings` or `managerSiteBookings`: where the new booking goes.
    var collection: String { labourBooking != nil ? "bookings" : "managerSiteBookings" }
    var newBookingId: UUID? { labourBooking?.id ?? managerBooking?.id }
    var newDocumentId: String? { labourBooking?.documentKey ?? managerBooking?.documentKey }
}

struct OfflineSaveManagerSiteBookingPayload: Codable {
    let booking: ManagerSiteBooking
    /// Changed fields (`BookingWritePatch.managerFieldNames`); nil for a create.
    var changedFields: [String]? = nil
    /// RULEBOOK 1.33.0: as `OfflineSaveBookingPayload.baselineFingerprint`.
    var baselineFingerprint: String? = nil
    /// RULEBOOK 1.33.0 §25 reopen: as `OfflineSaveBookingPayload.previousBooking`.
    var previousBooking: ManagerSiteBooking? = nil
}

struct OfflineSaveMaterialItemPayload: Codable {
    let material: MaterialItem
}

struct OfflineDeleteMaterialItemPayload: Codable {
    let materialId: UUID
}

struct OfflineSendMaterialRequestPayload: Codable {
    let request: MaterialOrderRequest
    let sendRecord: MaterialSendRecord?
}

// MARK: - Outbox entry

struct OfflineOutboxEntry: Identifiable, Codable, Equatable {
    enum Operation: String, Codable {
        case saveBooking
        case deleteBooking
        case saveManagerSiteBooking
        case deleteManagerSiteBooking
        case saveMaterialItem
        case deleteMaterialItem
        case sendMaterialRequest
        case saveDeadlines
        /// RULEBOOK §2 allowed offline: a leave request (create, edit own pending, ask to cancel).
        case saveAnnualLeaveRequest
        /// RULEBOOK §2 allowed offline: the signed-in user's own profile fields.
        case saveOwnProfileFields
        /// RULEBOOK §2 allowed offline: the signed-in user's own notification toggles.
        case saveOwnNotificationToggles
        /// RULEBOOK 1.86.0 §2 / §5: Replace chosen offline (`OfflineReplaceBookingPayload`). `entityId` is the new
        /// booking's UUID, so it shows "Pending sync".
        case replaceBooking
    }

    let id: UUID
    let organizationId: String
    let operation: Operation
    /// Stable id for deduplication (booking uuid, material uuid, send request id, etc.)
    let entityId: String
    let payload: Data
    let createdAt: Date
    var attemptCount: Int
    var lastError: String?
    /// The signed-in account that queued it. Replay drops the entry when another account is signed in.
    /// Nil only for entries queued before this field existed.
    var userId: String?
    /// RULEBOOK 1.190.0 §2: when this phone put the change aside at a sign-out the app made (epoch ms). Nil in `entries`.
    var keptSinceMs: Double? = nil
    /// It came back from such a sign-out: `keptChangeDecision` is asked before it is sent.
    var keptThroughSignOut: Bool? = nil

    var displayTitle: String {
        switch operation {
        case .saveBooking: return "Labour booking"
        case .deleteBooking: return "Delete labour booking"
        case .saveManagerSiteBooking: return "Schedule booking"
        case .deleteManagerSiteBooking: return "Delete schedule booking"
        case .saveMaterialItem: return "Material catalogue / job item"
        case .deleteMaterialItem: return "Remove material item"
        case .sendMaterialRequest: return "Material email — not sent yet"
        case .saveDeadlines: return "Deadlines"
        case .saveAnnualLeaveRequest: return "Annual leave request"
        case .saveOwnProfileFields: return "My profile"
        case .saveOwnNotificationToggles: return "My notifications"
        case .replaceBooking: return "Replace booking"
        }
    }

    var displayDetail: String {
        if let lastError, !lastError.isEmpty {
            return lastError
        }
        return createdAt.organizationText(date: .abbreviated, time: .shortened)
    }

    init(
        id: UUID = UUID(),
        organizationId: String,
        operation: Operation,
        entityId: String,
        payload: Data,
        createdAt: Date = Date(),
        attemptCount: Int = 0,
        lastError: String? = nil,
        userId: String? = nil
    ) {
        self.id = id
        self.organizationId = organizationId
        self.operation = operation
        self.entityId = entityId
        self.payload = payload
        self.createdAt = createdAt
        self.attemptCount = attemptCount
        self.lastError = lastError
        self.userId = userId
    }

    /// Whether this entry may replay for `signedInUserId`: never with nobody signed in, never for another
    /// account. An entry queued before `userId` existed falls back to its partial-update payload's user,
    /// else it cannot be told apart and replays (the rules still check the writer).
    func mayReplay(signedInUserId: String?) -> Bool {
        let signedIn = signedInUserId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !signedIn.isEmpty else { return false }
        let owner = queuedByUserId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return owner.isEmpty || owner == signedIn
    }

    /// The same entry (id, place in the queue, attempts, owner) with another payload.
    func replacingPayload(_ payload: Data) -> OfflineOutboxEntry {
        var copy = OfflineOutboxEntry(
            id: id,
            organizationId: organizationId,
            operation: operation,
            entityId: entityId,
            payload: payload,
            createdAt: createdAt,
            attemptCount: attemptCount,
            lastError: lastError,
            userId: userId
        )
        copy.keptThroughSignOut = keptThroughSignOut
        return copy
    }

    /// `userId`, else (older entries) the user stored in a partial-update payload.
    var queuedByUserId: String? {
        if let userId, !userId.isEmpty { return userId }
        switch operation {
        case .saveAnnualLeaveRequest, .saveOwnProfileFields, .saveOwnNotificationToggles:
            return (try? JSONDecoder().decode(OfflinePartialUpdatePayload.self, from: payload))?.userId
        default:
            return nil
        }
    }
}

// MARK: - Store

@MainActor
final class OfflineOutboxStore: ObservableObject {
    static let shared = OfflineOutboxStore()

    @Published private(set) var entries: [OfflineOutboxEntry] = []

    /// The last queued change the server refused for good (`bookingReplayRefusedIsFinal`), for the
    /// banner to show once. `BOOKING_REPLAY_REFUSED_MESSAGE` for a booking save.
    @Published var lastRefusalMessage: String?

    /// RULEBOOK 1.33.0: a notice after a change that went through (the signed-timesheet warning on a booking delete,
    /// `bookingDeleteSignedTimesheetWarning`), shown once by the offline banner.
    @Published var lastNoticeMessage: String?

    var pendingCount: Int { entries.count }
    /// Material quote / order emails still waiting on this phone (the wholesaler has not received them).
    var unsentMaterialEmailCount: Int { entries.filter { $0.operation == .sendMaterialRequest }.count }

    /// RULEBOOK §2 "Pending sync": the outbox still holds a change for this entity (booking UUID string,
    /// material id, `deadlines_{projectId}`, or the entity id passed to an `enqueue...` call below).
    func hasPendingSync(entityId: String) -> Bool {
        let key = entityId.uppercased()
        return entries.contains { $0.entityId.uppercased() == key }
    }

    /// Same as `hasPendingSync(entityId:)` for a booking or manager schedule booking id.
    func hasPendingSync(bookingId: UUID) -> Bool {
        hasPendingSync(entityId: bookingId.uuidString)
    }

    /// Labour bookings this device has queued to create or edit in `organizationId` (newest queued copy each), and the
    /// ids it has queued to delete. A server snapshot is overlaid with these until the outbox replays (§2).
    func pendingLabourBookings(organizationId: String) -> (saves: [Booking], deletedIds: Set<UUID>) {
        var saves: [Booking] = []
        var deleted = Set<UUID>()
        for entry in entries where entry.organizationId == organizationId {
            switch entry.operation {
            case .saveBooking:
                if let payload = try? decoder.decode(OfflineSaveBookingPayload.self, from: entry.payload) {
                    saves.removeAll { $0.id == payload.booking.id }
                    saves.append(payload.booking)
                }
            case .deleteBooking:
                if let payload = try? decoder.decode(OfflineDeleteBookingPayload.self, from: entry.payload) {
                    deleted.insert(payload.bookingId)
                }
            case .replaceBooking:
                // RULEBOOK 1.86.0: the new labour booking shows (Pending sync); replaced labour bookings stay gone.
                if let payload = try? decoder.decode(OfflineReplaceBookingPayload.self, from: entry.payload) {
                    if let booking = payload.labourBooking {
                        saves.removeAll { $0.id == booking.id }
                        saves.append(booking)
                    }
                    for row in payload.replaced where row.collection == "bookings" { deleted.insert(row.bookingId) }
                }
            default:
                break
            }
        }
        return (saves, deleted)
    }

    /// The manager schedule changes this device has queued in `organizationId`, as `offlinePendingBookingOverlay` reads a
    /// queue, and the waiting copy of each booking by lower-case id.
    func queuedManagerChanges(organizationId: String) -> (items: [[String: Any]], bookings: [String: ManagerSiteBooking]) {
        let collection = "managerSiteBookings"
        var items: [[String: Any]] = []
        var bookings: [String: ManagerSiteBooking] = [:]
        func item(_ operation: String, _ id: UUID, _ entry: OfflineOutboxEntry, booking: Bool) -> [String: Any] {
            var row: [String: Any] = [
                "operation": operation,
                "collection": collection,
                "bookingId": id.uuidString,
                "organizationId": entry.organizationId,
                "userId": entry.queuedByUserId ?? NSNull(),
            ]
            if booking { row["booking"] = ["id": id.uuidString, "waiting": true] as [String: Any] }
            return row
        }
        for entry in entries where entry.organizationId == organizationId {
            switch entry.operation {
            case .saveManagerSiteBooking:
                guard let payload = try? decoder.decode(OfflineSaveManagerSiteBookingPayload.self, from: entry.payload) else { continue }
                bookings[payload.booking.id.uuidString.lowercased()] = payload.booking
                items.append(item("save", payload.booking.id, entry, booking: true))
            case .deleteManagerSiteBooking:
                guard let id = (try? decoder.decode(OfflineDeleteBookingPayload.self, from: entry.payload))?.bookingId
                    ?? UUID(uuidString: entry.entityId) else { continue }
                items.append(item("delete", id, entry, booking: false))
            case .replaceBooking:
                guard let payload = try? decoder.decode(OfflineReplaceBookingPayload.self, from: entry.payload),
                      let newId = payload.newBookingId else { continue }
                var row = item("replace", newId, entry, booking: payload.managerBooking != nil)
                row["collection"] = payload.collection
                row["replaced"] = payload.replaced.map {
                    ["collection": $0.collection, "bookingId": $0.bookingId.uuidString]
                }
                if let booking = payload.managerBooking { bookings[newId.uuidString.lowercased()] = booking }
                items.append(row)
            default:
                continue
            }
        }
        return (items, bookings)
    }

    /// Booking ids this device has queued to delete in `organizationId` for `collection` (`bookings` or
    /// `managerSiteBookings`). A server or cache snapshot is filtered by these until the delete replays (§2).
    func pendingDeletedBookingIds(collection: String, organizationId: String) -> Set<UUID> {
        let operation: OfflineOutboxEntry.Operation = collection == "managerSiteBookings" ? .deleteManagerSiteBooking : .deleteBooking
        var ids = Set<UUID>()
        for entry in entries where entry.organizationId == organizationId && entry.operation == operation {
            if let payload = try? decoder.decode(OfflineDeleteBookingPayload.self, from: entry.payload) {
                ids.insert(payload.bookingId)
            } else if let id = UUID(uuidString: entry.entityId) {
                ids.insert(id)
            }
        }
        // RULEBOOK 1.86.0: a booking a queued Replace removes stays gone too.
        for entry in entries where entry.organizationId == organizationId && entry.operation == .replaceBooking {
            guard let payload = try? decoder.decode(OfflineReplaceBookingPayload.self, from: entry.payload) else { continue }
            for row in payload.replaced where row.collection == collection { ids.insert(row.bookingId) }
        }
        return ids
    }

    /// The queued Replace for an entry (the outbox sheet's Undo).
    func queuedReplace(entryId: UUID) -> (entry: OfflineOutboxEntry, payload: OfflineReplaceBookingPayload)? {
        guard let entry = entries.first(where: { $0.id == entryId }),
              entry.operation == .replaceBooking,
              let payload = try? decoder.decode(OfflineReplaceBookingPayload.self, from: entry.payload) else { return nil }
        return (entry, payload)
    }

    /// The queued Replace whose new booking is `bookingId`, if any.
    func queuedReplace(newBookingId bookingId: UUID) -> (entry: OfflineOutboxEntry, payload: OfflineReplaceBookingPayload)? {
        guard let entry = entries.first(where: {
            $0.operation == .replaceBooking && $0.entityId.caseInsensitiveCompare(bookingId.uuidString) == .orderedSame
        }), let payload = try? decoder.decode(OfflineReplaceBookingPayload.self, from: entry.payload) else { return nil }
        return (entry, payload)
    }

    /// RULEBOOK 1.86.0 `offlineReplaceReplayDecision` `dropLocal`: the person deleted the new booking of a queued
    /// Replace before it was sent. The whole item leaves the queue unsent and the replaced bookings come back on this
    /// device (`OfflineSyncCoordinator.postReplaceUndone`). False when no such item is queued, or while it is being
    /// replayed (the delete then goes through Firestore after it).
    @discardableResult
    func dropQueuedReplace(newBookingId bookingId: UUID) -> Bool {
        guard !isInFlight(bookingId: bookingId), let queued = queuedReplace(newBookingId: bookingId) else { return false }
        entries.removeAll { $0.id == queued.entry.id }
        persistToDisk()
        OfflineSyncCoordinator.postReplaceUndone(entry: queued.entry, payload: queued.payload, outbox: self)
        return true
    }

    /// RULEBOOK 1.86.0 §2 / §5 (owner decision 24 Nov): queues a Replace chosen offline as ONE item — `labour` or
    /// `manager` is the new booking, `targets` the bookings it removes as this phone showed them. Each replaced
    /// booking's queued edit is taken into the item (its baseline fingerprint is kept, as for an offline delete); one
    /// whose own create is still queued is marked `createdOffline` (never sent). Returns nil when queued, else why
    /// nothing was queued (a replaced booking that is itself the unsent new booking of another queued Replace).
    func enqueueReplaceBooking(
        labour: Booking? = nil,
        manager: ManagerSiteBooking? = nil,
        replacing targets: [BookingReplaceTarget],
        organizationId: String
    ) -> String? {
        guard let newId = labour?.id ?? manager?.id, !targets.isEmpty else { return "This booking could not be saved." }
        var labour = labour
        if var booking = labour, booking.operativeKey == nil, let stored = booking.writableOperativeId {
            booking.operativeKey = stored
            labour = booking
        }
        for target in targets {
            let id = target.labour?.id ?? target.manager?.id
            if let id, queuedReplace(newBookingId: id) != nil {
                return Self.replaceOfUnsentReplaceMessage
            }
            // Review of #293 (as offline delete, 1.33.1 fix 3): a replaced booking whose queued write is being sent
            // right now may land on the server mid-way; taking it as "created offline" would skip its delete.
            if let id, isInFlight(bookingId: id) {
                return Self.replaceWhileSendingMessage
            }
        }
        var replaced: [OfflineReplacedBooking] = []
        var removedEntryIds = Set<UUID>()
        for target in targets {
            guard let id = target.labour?.id ?? target.manager?.id else { return "This booking could not be saved." }
            var row = OfflineReplacedBooking(
                collection: target.ref.collection,
                documentId: target.ref.bookingId,
                bookingId: id,
                fingerprint: target.fingerprint,
                labourBooking: target.labour,
                managerBooking: target.manager
            )
            let saveOperation: OfflineOutboxEntry.Operation = target.ref.collection == "bookings" ? .saveBooking : .saveManagerSiteBooking
            if let existing = entries.first(where: {
                $0.operation == saveOperation && $0.entityId.caseInsensitiveCompare(id.uuidString) == .orderedSame
            }) {
                var isCreate = false
                var baseline: String?
                if saveOperation == .saveBooking, let old = try? decoder.decode(OfflineSaveBookingPayload.self, from: existing.payload) {
                    isCreate = old.changedFields == nil
                    baseline = old.baselineFingerprint
                } else if let old = try? decoder.decode(OfflineSaveManagerSiteBookingPayload.self, from: existing.payload) {
                    isCreate = old.changedFields == nil
                    baseline = old.baselineFingerprint
                }
                if isCreate {
                    row.createdOffline = true
                } else {
                    if let baseline { row.fingerprint = baseline }
                    if saveOperation == .saveBooking, let old = try? decoder.decode(OfflineSaveBookingPayload.self, from: existing.payload) {
                        row.queuedEditFields = old.changedFields
                        row.queuedEditPreviousLabour = old.previousBooking
                    } else if let old = try? decoder.decode(OfflineSaveManagerSiteBookingPayload.self, from: existing.payload) {
                        row.queuedEditFields = old.changedFields
                        row.queuedEditPreviousManager = old.previousBooking
                    }
                }
                removedEntryIds.insert(existing.id)
            }
            replaced.append(row)
        }
        let model = OfflineReplaceBookingPayload(labourBooking: labour, managerBooking: labour == nil ? manager : nil, replaced: replaced)
        guard let payload = try? encoder.encode(model) else { return "This booking could not be saved." }
        entries.removeAll { removedEntryIds.contains($0.id) }
        enqueue(
            OfflineOutboxEntry(organizationId: organizationId, operation: .replaceBooking, entityId: newId.uuidString, payload: payload),
            dedupeSameEntity: true
        )
        return nil
    }

    /// Shown when an offline Replace would remove a booking that is itself the unsent new booking of another queued
    /// Replace: the first must sync (or be undone) first, so no replaced booking is lost without a trace.
    /// RULEBOOK 1.175.0 §2: the words are the rulebook's, the same on every app.
    static var replaceOfUnsentReplaceMessage: String {
        CanonicalBusinessEngine.constant("OFFLINE_REPLACE_OF_UNSENT_REPLACE_MESSAGE", as: String.self) ?? "This booking could not be saved."
    }

    /// Shown when a booking to replace is being sent at that moment.
    static var replaceWhileSendingMessage: String {
        CanonicalBusinessEngine.constant("OFFLINE_REPLACE_WHILE_SENDING_MESSAGE", as: String.self) ?? "This booking could not be saved."
    }

    /// RULEBOOK 1.86.0: an offline edit of a queued Replace's new booking goes into that item (it is still a create),
    /// as an edit after a queued create stays a create. False when no Replace is queued for it.
    private func mergeIntoQueuedReplace(labour: Booking? = nil, manager: ManagerSiteBooking? = nil) -> Bool {
        // Review of #293: while the Replace is being sent, an edit is an ordinary queued edit (it replays after the
        // create); merged into the entry being removed it would be lost.
        guard let id = labour?.id ?? manager?.id, !isInFlight(bookingId: id),
              let index = entries.firstIndex(where: {
                  $0.operation == .replaceBooking && $0.entityId.caseInsensitiveCompare(id.uuidString) == .orderedSame
              }),
              var payload = try? decoder.decode(OfflineReplaceBookingPayload.self, from: entries[index].payload) else { return false }
        if let labour, payload.labourBooking != nil { payload.labourBooking = labour }
        else if let manager, payload.managerBooking != nil { payload.managerBooking = manager }
        else { return false }
        guard let data = try? encoder.encode(payload) else { return false }
        entries[index] = entries[index].replacingPayload(data)
        persistToDisk()
        return true
    }

    /// The queued delete for an entity, if any (the outbox sheet's Undo).
    func queuedDelete(entryId: UUID) -> (entry: OfflineOutboxEntry, payload: OfflineDeleteBookingPayload)? {
        guard let entry = entries.first(where: { $0.id == entryId }),
              entry.operation == .deleteBooking || entry.operation == .deleteManagerSiteBooking,
              let payload = try? decoder.decode(OfflineDeleteBookingPayload.self, from: entry.payload) else { return nil }
        return (entry, payload)
    }

    /// Every entity id with a queued change.
    var pendingEntityIds: Set<String> {
        Set(entries.map { $0.entityId.uppercased() })
    }
    var failedCount: Int { entries.filter { ($0.lastError ?? "").isEmpty == false }.count }

    private let storageKey: String
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private init() {
        storageKey = "offline_outbox_v1"
        loadFromDisk()
    }

    #if DEBUG
    /// Tests only: a separate, empty store saved under its own key, so a test never touches the device's queue.
    init(isolatedStorageKey: String) {
        storageKey = isolatedStorageKey
        UserDefaults.standard.removeObject(forKey: isolatedStorageKey)
        UserDefaults.standard.removeObject(forKey: isolatedStorageKey + Self.keptKeySuffix)
    }
    #endif

    // MARK: - Enqueue helpers

    /// Queues a booking save. `changedFields` nil queues a create (the whole booking); otherwise only
    /// those fields are written on replay. A second edit before replay adds its fields to the first;
    /// an edit after a queued create stays a create with the newer values.
    func enqueueSaveBooking(
        _ booking: Booking,
        changedFields: Set<String>? = nil,
        organizationId: String,
        baselineFingerprint: String? = nil,
        previous: Booking? = nil
    ) {
        // The person's stored id travels with the queued booking, so a replay after a restart (when this phone's
        // in-memory id map is empty again) still writes that id and never an unresolved one (`BookingPersonResolution`).
        var booking = booking
        if booking.operativeKey == nil, let stored = booking.writableOperativeId { booking.operativeKey = stored }
        // RULEBOOK 1.86.0: the new booking of a queued Replace is still a create inside that item.
        if mergeIntoQueuedReplace(labour: booking) { return }
        var fields: [String]? = changedFields.map { Array($0).sorted() }
        // RULEBOOK 1.33.0: the first queued edit keeps the fingerprint of the copy last synced from the server.
        var baseline = changedFields == nil ? nil : baselineFingerprint
        // ... and that copy itself, for the overtime reopen notice on replay (§25).
        var previousCopy = changedFields == nil ? nil : previous
        if let existing = entries.first(where: { $0.entityId == booking.id.uuidString && $0.operation == .saveBooking }),
           let old = try? decoder.decode(OfflineSaveBookingPayload.self, from: existing.payload) {
            fields = Self.mergedChangedFields(old.changedFields, fields)
            baseline = fields == nil ? nil : (old.baselineFingerprint ?? baseline)
            previousCopy = fields == nil ? nil : (old.previousBooking ?? previousCopy)
        }
        guard let payload = try? encoder.encode(
            OfflineSaveBookingPayload(booking: booking, changedFields: fields, baselineFingerprint: baseline, previousBooking: previousCopy)
        ) else { return }
        enqueue(
            OfflineOutboxEntry(
                organizationId: organizationId,
                operation: .saveBooking,
                entityId: booking.id.uuidString,
                payload: payload
            ),
            dedupeSameEntity: true
        )
    }

    /// RULEBOOK 1.33.0 §25 reopen, one notice per change: an online edit of this booking reached the server while an
    /// older edit of it still waits in the outbox. The online write has already told the PAYE person, so the queued
    /// entry forgets its "before" copy and replays silently (`OfflineSyncCoordinator` notifies only with one). The
    /// entry itself — its booking, fields, baseline and place in the queue — is left exactly as it was.
    func clearReopenBaseline(bookingId: UUID) {
        guard let index = entries.firstIndex(where: { $0.entityId == bookingId.uuidString && $0.operation == .saveBooking }),
              var payload = try? decoder.decode(OfflineSaveBookingPayload.self, from: entries[index].payload),
              payload.previousBooking != nil else { return }
        payload.previousBooking = nil
        guard let data = try? encoder.encode(payload) else { return }
        entries[index] = entries[index].replacingPayload(data)
        persistToDisk()
    }

    /// As `clearReopenBaseline(bookingId:)` for a queued manager schedule booking edit.
    func clearManagerSiteReopenBaseline(bookingId: UUID) {
        guard let index = entries.firstIndex(where: { $0.entityId == bookingId.uuidString && $0.operation == .saveManagerSiteBooking }),
              var payload = try? decoder.decode(OfflineSaveManagerSiteBookingPayload.self, from: entries[index].payload),
              payload.previousBooking != nil else { return }
        payload.previousBooking = nil
        guard let data = try? encoder.encode(payload) else { return }
        entries[index] = entries[index].replacingPayload(data)
        persistToDisk()
    }

    /// What queuing an offline delete did (RULEBOOK 1.33.0).
    enum OfflineDeleteQueueResult: Equatable {
        /// Queued with the fingerprint of the copy last synced; replays with its tombstone.
        case queued
        /// The booking was created offline and never reached the server: its queued create is removed and nothing
        /// is sent (`offlineDeleteReplayDecision` `dropLocal`).
        case droppedLocal
    }

    /// What `discardQueuedBookingSaves` removed (1.33.1 review item 5).
    enum QueuedBookingSave: Equatable {
        case nothing
        /// A create queued offline: it never reached the server.
        case create
        /// A queued edit, with the fingerprint of the copy last synced (its baseline) when it has one.
        case edit(baseline: String?)
    }

    /// 1.33.1 review item 5: a labour or manager schedule booking deleted through Firestore (not the outbox). Its
    /// queued changes are removed, as `enqueueDeleteBooking` / `enqueueDeleteManagerSiteBooking` replace a queued edit
    /// (RULEBOOK §2): left in place, a queued edit would replay after the delete and be refused against its tombstone.
    @discardableResult
    func discardQueuedBookingSaves(bookingId: UUID) -> QueuedBookingSave {
        takeQueuedBookingSaves(bookingId: bookingId).kind
    }

    /// What `takeQueuedBookingSaves` took out of the queue: what kind of change it was, and the entries themselves so
    /// a delete that does not go through can put them back (`requeueBookingSaves`).
    struct TakenBookingSaves: Equatable {
        let kind: QueuedBookingSave
        let entries: [OfflineOutboxEntry]

        static let nothingTaken = TakenBookingSaves(kind: .nothing, entries: [])
    }

    /// 1.33.1 review fix 1: as `discardQueuedBookingSaves`, returning the removed entries. The delete through Firestore
    /// keeps them until it knows the outcome: confirmed, they are dropped; refused or failed, they go back in the queue
    /// (`requeueBookingSaves`) so the edit the booking is restored with still syncs.
    func takeQueuedBookingSaves(bookingId: UUID) -> TakenBookingSaves {
        let entityId = bookingId.uuidString
        let saves = entries.filter {
            $0.entityId.caseInsensitiveCompare(entityId) == .orderedSame
                && ($0.operation == .saveBooking || $0.operation == .saveManagerSiteBooking)
        }
        guard !saves.isEmpty else { return .nothingTaken }
        var result = QueuedBookingSave.edit(baseline: nil)
        for entry in saves {
            var isCreate = false
            var baseline: String?
            if entry.operation == .saveBooking, let old = try? decoder.decode(OfflineSaveBookingPayload.self, from: entry.payload) {
                isCreate = old.changedFields == nil
                baseline = old.baselineFingerprint
            } else if entry.operation == .saveManagerSiteBooking,
                      let old = try? decoder.decode(OfflineSaveManagerSiteBookingPayload.self, from: entry.payload) {
                isCreate = old.changedFields == nil
                baseline = old.baselineFingerprint
            }
            if isCreate {
                result = .create
                break
            }
            if case .edit(baseline: nil) = result, let baseline { result = .edit(baseline: baseline) }
        }
        let ids = Set(saves.map(\.id))
        entries.removeAll { ids.contains($0.id) }
        persistToDisk()
        return TakenBookingSaves(kind: result, entries: saves)
    }

    /// 1.33.1 review fix 1: puts back booking saves a delete took out (`takeQueuedBookingSaves`) when that delete was
    /// refused or failed, so the booking's queued edit still syncs. An entry already back is skipped; a save queued for
    /// the same booking since then is merged with the older one (fields added up, the older baseline and place in the
    /// queue kept, the newer booking copy written). Nothing is put back while a delete of that booking is queued.
    func requeueBookingSaves(_ taken: [OfflineOutboxEntry]) {
        guard !taken.isEmpty else { return }
        var changed = false
        for old in taken.sorted(by: { $0.createdAt < $1.createdAt }) {
            guard old.operation == .saveBooking || old.operation == .saveManagerSiteBooking else { continue }
            if entries.contains(where: { $0.id == old.id }) { continue }
            let deleteOperation: OfflineOutboxEntry.Operation = old.operation == .saveBooking ? .deleteBooking : .deleteManagerSiteBooking
            if entries.contains(where: {
                $0.operation == deleteOperation && $0.entityId.caseInsensitiveCompare(old.entityId) == .orderedSame
            }) { continue }
            if let index = entries.firstIndex(where: {
                $0.operation == old.operation && $0.entityId.caseInsensitiveCompare(old.entityId) == .orderedSame
            }) {
                guard let mergedPayload = Self.mergedSavePayload(older: old, newer: entries[index], decoder: decoder, encoder: encoder) else {
                    continue
                }
                let newer = entries[index]
                entries[index] = OfflineOutboxEntry(
                    id: old.id,
                    organizationId: newer.organizationId,
                    operation: newer.operation,
                    entityId: newer.entityId,
                    payload: mergedPayload,
                    createdAt: old.createdAt,
                    attemptCount: 0,
                    lastError: nil,
                    userId: newer.userId ?? old.userId
                )
                if old.keptThroughSignOut == true || newer.keptThroughSignOut == true {
                    entries[index].keptThroughSignOut = true
                }
            } else {
                entries.append(old)
            }
            changed = true
        }
        guard changed else { return }
        entries.sort { $0.createdAt < $1.createdAt }
        persistToDisk()
    }

    /// The payload of an older and a newer queued save of one booking as one: the newer booking copy, the changed
    /// fields added up (a create stays a create), the older baseline fingerprint and the older copy before the first
    /// edit (`previousBooking`, for the §25 overtime reopen notice).
    private static func mergedSavePayload(
        older: OfflineOutboxEntry,
        newer: OfflineOutboxEntry,
        decoder: JSONDecoder,
        encoder: JSONEncoder
    ) -> Data? {
        switch newer.operation {
        case .saveBooking:
            guard let o = try? decoder.decode(OfflineSaveBookingPayload.self, from: older.payload),
                  let n = try? decoder.decode(OfflineSaveBookingPayload.self, from: newer.payload) else { return nil }
            let fields = mergedChangedFields(o.changedFields, n.changedFields)
            return try? encoder.encode(OfflineSaveBookingPayload(
                booking: n.booking,
                changedFields: fields,
                baselineFingerprint: fields == nil ? nil : (o.baselineFingerprint ?? n.baselineFingerprint),
                // §25 reopen: the booking as last synced, before the older (first) edit.
                previousBooking: fields == nil ? nil : (o.previousBooking ?? n.previousBooking)
            ))
        case .saveManagerSiteBooking:
            guard let o = try? decoder.decode(OfflineSaveManagerSiteBookingPayload.self, from: older.payload),
                  let n = try? decoder.decode(OfflineSaveManagerSiteBookingPayload.self, from: newer.payload) else { return nil }
            let fields = mergedChangedFields(o.changedFields, n.changedFields)
            return try? encoder.encode(OfflineSaveManagerSiteBookingPayload(
                booking: n.booking,
                changedFields: fields,
                baselineFingerprint: fields == nil ? nil : (o.baselineFingerprint ?? n.baselineFingerprint),
                previousBooking: fields == nil ? nil : (o.previousBooking ?? n.previousBooking)
            ))
        default:
            return nil
        }
    }

    // MARK: - In flight (1.33.1 review fix 3)

    /// Entity ids (upper case) whose queued entry `OfflineSyncCoordinator.processOutbox` is replaying right now. Such
    /// an entry is already out of the app's hands: a delete of that booking goes through Firestore after it, never
    /// "nothing to send" (a replayed create would land afterwards and bring the booking back).
    private(set) var inFlightEntityIds: Set<String> = []

    func markInFlight(entityId: String) {
        inFlightEntityIds.insert(entityId.uppercased())
    }

    func clearInFlight(entityId: String) {
        inFlightEntityIds.remove(entityId.uppercased())
    }

    /// Outbox entry ids a replay pass has claimed. A second pass that runs at the same time (the 60 s timer, Retry now,
    /// pull-to-refresh, foreground, sign-out) skips a claimed entry, so a queued material email is never sent twice.
    private(set) var claimedEntryIds: Set<UUID> = []

    /// Claims `id` for one replay; false when another pass already holds it.
    func claimEntryForReplay(id: UUID) -> Bool {
        claimedEntryIds.insert(id).inserted
    }

    func releaseEntryClaim(id: UUID) {
        claimedEntryIds.remove(id)
    }

    /// Entries the sync can still retry on its own for `signedInUserId`: queued by that account (or by an older build
    /// that did not record the account) and under the attempt limit. Stuck entries wait for Retry or Discard.
    func autoRetryableCount(signedInUserId: String?) -> Int {
        entries.filter {
            $0.mayReplay(signedInUserId: signedInUserId) && !OfflineSyncCoordinator.reachedAttemptLimit($0)
        }.count
    }

    func isInFlight(bookingId: UUID) -> Bool {
        inFlightEntityIds.contains(bookingId.uuidString.uppercased())
    }

    /// Waits (bounded) until the entry being replayed for `bookingId` has finished, so a delete is handed to Firestore
    /// after the replayed write. Returns at once when nothing is in flight.
    func waitUntilNotInFlight(bookingId: UUID, timeoutSeconds: Double) async {
        let deadline = Date().addingTimeInterval(max(0, timeoutSeconds))
        while isInFlight(bookingId: bookingId), Date() < deadline {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    /// RULEBOOK 1.33.0 (owner decision 4 Nov "Offline delete on iOS"): queues the delete of a labour booking with
    /// `fingerprint` (`bookingDeleteFingerprint` of this device's copy). A queued create of the same booking is dropped
    /// instead (created and deleted offline sends nothing); a queued edit is replaced, and its baseline (the copy
    /// last synced) is the fingerprint kept.
    @discardableResult
    func enqueueDeleteBooking(
        _ booking: Booking, fingerprint: String, organizationId: String, sendsCancelledNotice: Bool = true
    ) -> OfflineDeleteQueueResult {
        // RULEBOOK 1.86.0 `dropLocal`: the new booking of a queued Replace, deleted before it was sent.
        if dropQueuedReplace(newBookingId: booking.id) { return .droppedLocal }
        let entityId = booking.id.uuidString
        var baseline = fingerprint
        if let existing = entries.first(where: { $0.entityId == entityId && $0.operation == .saveBooking }),
           let old = try? decoder.decode(OfflineSaveBookingPayload.self, from: existing.payload) {
            if old.changedFields == nil {
                removePending(forEntityId: entityId)
                persistToDisk()
                return .droppedLocal
            }
            baseline = old.baselineFingerprint ?? fingerprint
        }
        let model = OfflineDeleteBookingPayload(
            bookingId: booking.id,
            documentId: booking.documentKey,
            collection: "bookings",
            fingerprint: baseline,
            labourBooking: booking,
            sendsCancelledNotice: sendsCancelledNotice ? nil : false
        )
        guard let payload = try? encoder.encode(model) else { return .queued }
        removePending(forEntityId: entityId)
        enqueue(
            OfflineOutboxEntry(organizationId: organizationId, operation: .deleteBooking, entityId: entityId, payload: payload),
            dedupeSameEntity: true
        )
        return .queued
    }

    /// RULEBOOK 1.138.1 §13: a delete queued as part of an edit turned out to be a cancellation (the new save was refused).
    func tellQueuedDelete(bookingId: UUID) {
        guard let index = entries.firstIndex(where: {
            ($0.operation == .deleteBooking || $0.operation == .deleteManagerSiteBooking)
                && $0.entityId.caseInsensitiveCompare(bookingId.uuidString) == .orderedSame
        }), var model = try? decoder.decode(OfflineDeleteBookingPayload.self, from: entries[index].payload),
              model.sendsCancelledNotice == false else { return }
        model.sendsCancelledNotice = nil
        guard let payload = try? encoder.encode(model) else { return }
        let old = entries[index]
        entries[index] = OfflineOutboxEntry(
            id: old.id,
            organizationId: old.organizationId,
            operation: old.operation,
            entityId: old.entityId,
            payload: payload,
            createdAt: old.createdAt,
            attemptCount: old.attemptCount,
            lastError: old.lastError,
            userId: old.userId
        )
        entries[index].keptThroughSignOut = old.keptThroughSignOut
        persistToDisk()
    }

    /// As `enqueueDeleteBooking` for a manager schedule booking. The document id is kept as stored, so a lower-case
    /// id written by web is deleted under its own spelling (1.33.0: the lower-case schedule id fix).
    @discardableResult
    func enqueueDeleteManagerSiteBooking(
        _ booking: ManagerSiteBooking, fingerprint: String, organizationId: String, sendsCancelledNotice: Bool = true
    ) -> OfflineDeleteQueueResult {
        // RULEBOOK 1.86.0 `dropLocal`: the new booking of a queued Replace, deleted before it was sent.
        if dropQueuedReplace(newBookingId: booking.id) { return .droppedLocal }
        let entityId = booking.id.uuidString
        var baseline = fingerprint
        if let existing = entries.first(where: { $0.entityId == entityId && $0.operation == .saveManagerSiteBooking }),
           let old = try? decoder.decode(OfflineSaveManagerSiteBookingPayload.self, from: existing.payload) {
            if old.changedFields == nil {
                removePending(forEntityId: entityId)
                persistToDisk()
                return .droppedLocal
            }
            baseline = old.baselineFingerprint ?? fingerprint
        }
        let model = OfflineDeleteBookingPayload(
            bookingId: booking.id,
            documentId: booking.documentKey,
            collection: "managerSiteBookings",
            fingerprint: baseline,
            managerBooking: booking,
            sendsCancelledNotice: sendsCancelledNotice ? nil : false
        )
        guard let payload = try? encoder.encode(model) else { return .queued }
        removePending(forEntityId: entityId)
        enqueue(
            OfflineOutboxEntry(organizationId: organizationId, operation: .deleteManagerSiteBooking, entityId: entityId, payload: payload),
            dedupeSameEntity: true
        )
        return .queued
    }

    /// Queues a manager schedule booking save; `changedFields` as in `enqueueSaveBooking`.
    func enqueueSaveManagerSiteBooking(
        _ booking: ManagerSiteBooking,
        changedFields: Set<String>? = nil,
        organizationId: String,
        baselineFingerprint: String? = nil,
        previous: ManagerSiteBooking? = nil
    ) {
        // RULEBOOK 1.86.0: the new booking of a queued Replace is still a create inside that item.
        if mergeIntoQueuedReplace(manager: booking) { return }
        var fields: [String]? = changedFields.map { Array($0).sorted() }
        var baseline = changedFields == nil ? nil : baselineFingerprint
        var previousCopy = changedFields == nil ? nil : previous
        if let existing = entries.first(where: { $0.entityId == booking.id.uuidString && $0.operation == .saveManagerSiteBooking }),
           let old = try? decoder.decode(OfflineSaveManagerSiteBookingPayload.self, from: existing.payload) {
            fields = Self.mergedChangedFields(old.changedFields, fields)
            baseline = fields == nil ? nil : (old.baselineFingerprint ?? baseline)
            previousCopy = fields == nil ? nil : (old.previousBooking ?? previousCopy)
        }
        guard let payload = try? encoder.encode(
            OfflineSaveManagerSiteBookingPayload(
                booking: booking, changedFields: fields, baselineFingerprint: baseline, previousBooking: previousCopy
            )
        ) else { return }
        enqueue(
            OfflineOutboxEntry(
                organizationId: organizationId,
                operation: .saveManagerSiteBooking,
                entityId: booking.id.uuidString,
                payload: payload
            ),
            dedupeSameEntity: true
        )
    }

    func enqueueSaveMaterialItem(_ material: MaterialItem, organizationId: String) {
        guard let payload = try? encoder.encode(OfflineSaveMaterialItemPayload(material: material)) else { return }
        enqueue(
            OfflineOutboxEntry(
                organizationId: organizationId,
                operation: .saveMaterialItem,
                entityId: material.id.uuidString,
                payload: payload
            ),
            dedupeSameEntity: true
        )
    }

    func enqueueDeleteMaterialItem(_ materialId: UUID, organizationId: String) {
        guard let payload = try? encoder.encode(OfflineDeleteMaterialItemPayload(materialId: materialId)) else { return }
        removePending(forEntityId: materialId.uuidString)
        enqueue(
            OfflineOutboxEntry(
                organizationId: organizationId,
                operation: .deleteMaterialItem,
                entityId: materialId.uuidString,
                payload: payload
            ),
            dedupeSameEntity: false
        )
    }

    func enqueueSendMaterialRequest(
        _ request: MaterialOrderRequest,
        sendRecord: MaterialSendRecord?,
        organizationId: String
    ) {
        // The `sendEmail` idempotency key is fixed here, once, and stored with the entry: every replay sends the same
        // `requestId`, so a replay after a crash or timeout is never emailed twice (web functions/email/requestDedupe.js).
        let requestId = MaterialRequestEmailPayload.requestIdValue(request.requestId)
            ?? sendRecord?.id.uuidString
            ?? UUID().uuidString
        let entityId = sendRecord?.id.uuidString ?? requestId
        var queued = request
        queued.requestId = requestId
        guard let payload = try? encoder.encode(
            OfflineSendMaterialRequestPayload(request: queued, sendRecord: sendRecord)
        ) else { return }
        enqueue(
            OfflineOutboxEntry(
                organizationId: organizationId,
                operation: .sendMaterialRequest,
                entityId: entityId,
                payload: payload
            ),
            dedupeSameEntity: false
        )
    }

    func enqueueSaveDeadlines(
        projectId: UUID,
        isSmallWorks: Bool,
        items: [DLDeadline],
        baseUpdatedAt: Date?,
        organizationId: String
    ) {
        let entityId = "deadlines_\(projectId.uuidString)"
        var preservedBase = baseUpdatedAt
        if let existing = entries.first(where: { $0.entityId == entityId && $0.operation == .saveDeadlines }),
           let old = try? JSONDecoder().decode(OfflineSaveDeadlinesPayload.self, from: existing.payload) {
            preservedBase = old.baseUpdatedAt ?? baseUpdatedAt
        }
        let payloadModel = OfflineSaveDeadlinesPayload(
            projectId: projectId,
            isSmallWorks: isSmallWorks,
            baseUpdatedAt: preservedBase,
            items: OfflineDeadlineCodec.records(from: items)
        )
        guard let payload = try? encoder.encode(payloadModel) else { return }
        enqueue(
            OfflineOutboxEntry(
                organizationId: organizationId,
                operation: .saveDeadlines,
                entityId: entityId,
                payload: payload
            ),
            dedupeSameEntity: true
        )
    }

    /// RULEBOOK §2: queue an annual leave request write. `fields` are the changed fields only
    /// (dotted keys allowed unless `isCreate`). `isCreate` is true only for a new request document.
    /// `entityId` defaults to the request id (last path segment), for `hasPendingSync(entityId:)`.
    func enqueueAnnualLeaveRequest(
        documentPath: String,
        fields: [String: OfflineFieldValue],
        isCreate: Bool,
        userId: String,
        organizationId: String,
        entityId: String? = nil,
        before: [String: OfflineFieldValue]? = nil
    ) {
        enqueuePartialUpdate(
            operation: .saveAnnualLeaveRequest,
            documentPath: documentPath,
            fields: fields,
            isCreate: isCreate,
            userId: userId,
            organizationId: organizationId,
            entityId: entityId,
            before: before
        )
    }

    /// RULEBOOK §2: queue the signed-in user's own profile fields on `users/{userId}` (partial update).
    /// Pay, role, line manager, active flag, employment type and permissions are not "own profile
    /// fields" (§16) and must not be passed here.
    /// `replacesDocument`: the fields are the whole document (`users/{uid}/private/taxIds`), replayed as a set.
    /// `stampsWriteMetadata` false for a document whose rules allow only its own keys.
    func enqueueOwnProfileFields(
        userId: String,
        fields: [String: OfflineFieldValue],
        organizationId: String,
        documentPath: String? = nil,
        replacesDocument: Bool = false,
        stampsWriteMetadata: Bool = true,
        entityId: String? = nil,
        before: [String: OfflineFieldValue]? = nil
    ) {
        enqueuePartialUpdate(
            operation: .saveOwnProfileFields,
            documentPath: documentPath ?? "users/\(userId)",
            fields: fields,
            isCreate: replacesDocument,
            userId: userId,
            organizationId: organizationId,
            entityId: entityId ?? "profile_\(userId)",
            stampsWriteMetadata: stampsWriteMetadata,
            before: before
        )
    }

    /// RULEBOOK §2: queue the signed-in user's own notification toggles, e.g. dotted
    /// `notificationPreferences.{key}` on `users/{userId}` (partial update).
    func enqueueOwnNotificationToggles(
        userId: String,
        fields: [String: OfflineFieldValue],
        organizationId: String,
        documentPath: String? = nil,
        before: [String: OfflineFieldValue]? = nil
    ) {
        enqueuePartialUpdate(
            operation: .saveOwnNotificationToggles,
            documentPath: documentPath ?? "users/\(userId)",
            fields: fields,
            isCreate: false,
            userId: userId,
            organizationId: organizationId,
            entityId: "notifications_\(userId)",
            before: before
        )
    }

    /// One outbox row per document: a later change merges its fields into the queued one.
    private func enqueuePartialUpdate(
        operation: OfflineOutboxEntry.Operation,
        documentPath: String,
        fields: [String: OfflineFieldValue],
        isCreate: Bool,
        userId: String,
        organizationId: String,
        entityId: String?,
        stampsWriteMetadata: Bool = true,
        before: [String: OfflineFieldValue]? = nil
    ) {
        guard !fields.isEmpty, !documentPath.isEmpty, !userId.isEmpty else { return }
        let key = entityId ?? documentPath.split(separator: "/").last.map(String.init) ?? documentPath
        var merged = fields
        var create = isCreate
        // The first queued change keeps what the phone had before it; not known for one means not known for both.
        var seen = before
        if let existing = entries.first(where: { $0.entityId == key && $0.operation == operation }),
           let old = try? decoder.decode(OfflinePartialUpdatePayload.self, from: existing.payload),
           old.documentPath == documentPath {
            merged = old.fields.merging(fields) { _, new in new }
            create = old.isCreate || isCreate
            if let known = old.before, let before { seen = before.merging(known) { _, first in first } } else { seen = nil }
        }
        let payloadModel = OfflinePartialUpdatePayload(
            documentPath: documentPath,
            fields: merged,
            isCreate: create,
            userId: userId,
            stampsWriteMetadata: stampsWriteMetadata ? nil : false,
            before: seen
        )
        guard let payload = try? encoder.encode(payloadModel) else { return }
        enqueue(
            OfflineOutboxEntry(
                organizationId: organizationId,
                operation: operation,
                entityId: key,
                payload: payload
            ),
            dedupeSameEntity: true
        )
    }

    /// A queued create stays a create (nil); two edits add up.
    private static func mergedChangedFields(_ old: [String]?, _ new: [String]?) -> [String]? {
        guard let old, let new else { return nil }
        return Array(Set(old).union(new)).sorted()
    }

    // MARK: - Queue management

    func removeEntry(id: UUID) {
        entries.removeAll { $0.id == id }
        persistToDisk()
    }

    /// `countsAsAttempt` false (a background timer pass): the error is shown but the try is not counted, so the timer
    /// never uses up the attempt limit on its own.
    func markFailed(id: UUID, error: String, countsAsAttempt: Bool = true) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        if countsAsAttempt { entries[index].attemptCount += 1 }
        entries[index].lastError = error
        persistToDisk()
    }

    /// Retry after the attempt limit: the entry is tried again from the start.
    func resetAttempts(id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].attemptCount = 0
        entries[index].lastError = nil
        persistToDisk()
    }

    func clearAll() {
        entries.removeAll()
        lastRefusalMessage = nil
        persistToDisk()
    }

    // MARK: - Kept through a sign-out the app made (RULEBOOK 1.190.0 §2, `waitingChangesPlan`)

    private static let keptKeySuffix = "_kept"

    /// Changes put aside when the app signed somebody out. They are not in `entries`, so nobody else who signs in on
    /// this phone sees, counts, sends or removes them. They come back with `takeBackKept`.
    private(set) var kept: [OfflineOutboxEntry] = []

    private static func planItems(_ list: [OfflineOutboxEntry]) -> [[String: Any]] {
        list.map { entry in
            [
                "id": entry.id.uuidString,
                "organizationId": entry.organizationId,
                "userId": entry.queuedByUserId ?? NSNull(),
                "keptSinceMs": entry.keptSinceMs ?? NSNull(),
            ] as [String: Any]
        }
    }

    /// The app signed `userId` out: everything waiting on this phone is put aside, theirs with their account and the
    /// time. Returns how many of their own are kept.
    @discardableResult
    func signedOutByApp(userId: String, nowMs: Double = Date().timeIntervalSince1970 * 1000) -> Int {
        let all = kept + entries
        // The script not answering removes nothing.
        let removed = CanonicalBusinessEngine.waitingChangesPlan(
            moment: "signedOutByApp", items: Self.planItems(all), userId: userId, organizationId: nil, nowMs: nowMs
        )?.remove ?? []
        var own = 0
        kept = all.filter { !removed.contains($0.id.uuidString) }.map { entry in
            guard entry.mayReplay(signedInUserId: userId) else { return entry }
            own += 1
            var entry = entry
            if (entry.userId ?? "").isEmpty { entry.userId = userId }
            if entry.keptSinceMs == nil { entry.keptSinceMs = nowMs }
            return entry
        }
        entries.removeAll()
        lastRefusalMessage = nil
        persistToDisk()
        return own
    }

    /// `userId` chose to sign out (they were asked): their own changes go, anybody else's stay put aside.
    func signedOutByPerson(userId: String?, nowMs: Double = Date().timeIntervalSince1970 * 1000) {
        let all = kept + entries
        guard let userId, !userId.isEmpty, let plan = CanonicalBusinessEngine.waitingChangesPlan(
            moment: "signedOutByPerson", items: Self.planItems(all), userId: userId, organizationId: nil, nowMs: nowMs
        ) else {
            clearAll()
            return
        }
        kept = all.filter { !plan.remove.contains($0.id.uuidString) }
        entries.removeAll()
        lastRefusalMessage = nil
        persistToDisk()
    }

    /// `userId` is signed in with `organizationId` open: their kept changes for that company go back in the queue. What
    /// is not sent any more is returned with its reason, for "Not synced". The rest stays put aside.
    func takeBackKept(
        userId: String, organizationId: String, nowMs: Double = Date().timeIntervalSince1970 * 1000
    ) -> [(entry: OfflineOutboxEntry, reason: String)] {
        guard !kept.isEmpty, let plan = CanonicalBusinessEngine.waitingChangesPlan(
            moment: "signedIn", items: Self.planItems(kept), userId: userId, organizationId: organizationId, nowMs: nowMs
        ), !plan.send.isEmpty || !plan.notSent.isEmpty else { return [] }
        var back: [OfflineOutboxEntry] = []
        var notSent: [(entry: OfflineOutboxEntry, reason: String)] = []
        var left: [OfflineOutboxEntry] = []
        for entry in kept {
            let id = entry.id.uuidString
            if plan.send.contains(id) {
                var entry = entry
                entry.keptSinceMs = nil
                entry.keptThroughSignOut = true
                if (entry.userId ?? "").isEmpty { entry.userId = userId }
                back.append(entry)
            } else if let reason = plan.notSent[id] {
                notSent.append((entry: entry, reason: reason))
            } else {
                left.append(entry)
            }
        }
        kept = left
        let bookingSaves = back.filter { $0.operation == .saveBooking || $0.operation == .saveManagerSiteBooking }
        entries.append(contentsOf: back.filter { $0.operation != .saveBooking && $0.operation != .saveManagerSiteBooking })
        entries.sort { $0.createdAt < $1.createdAt }
        // With a change of the same booking made since, the two become one (`requeueBookingSaves`).
        requeueBookingSaves(bookingSaves)
        persistToDisk()
        return notSent
    }

    /// An entry of another account found in the queue while somebody else is signed in: put aside for its owner.
    func setAsideForItsOwner(id: UUID, nowMs: Double = Date().timeIntervalSince1970 * 1000) {
        guard var entry = entries.first(where: { $0.id == id }) else { return }
        if entry.keptSinceMs == nil { entry.keptSinceMs = nowMs }
        entries.removeAll { $0.id == id }
        kept.append(entry)
        persistToDisk()
    }

    /// How many put-aside changes are `userId`'s own (for another company): the sign-out question counts them too.
    func ownKeptCount(userId: String?) -> Int {
        kept.filter { $0.mayReplay(signedInUserId: userId) }.count
    }

    /// A refused replay is final (RULEBOOK §2): the item leaves the queue, it is not retried.
    func removeRefused(id: UUID, message: String) {
        entries.removeAll { $0.id == id }
        lastRefusalMessage = message
        persistToDisk()
    }

    private func enqueue(_ entry: OfflineOutboxEntry, dedupeSameEntity: Bool) {
        var entry = entry
        if (entry.userId ?? "").isEmpty {
            // Every entry records who queued it, so it never replays for another account.
            entry.userId = Auth.auth().currentUser?.uid
        }
        if dedupeSameEntity {
            if entries.contains(where: {
                $0.entityId == entry.entityId && $0.operation == entry.operation && $0.keptThroughSignOut == true
            }) {
                entry.keptThroughSignOut = true
            }
            entries.removeAll { $0.entityId == entry.entityId && $0.operation == entry.operation }
        }
        entries.append(entry)
        entries.sort { $0.createdAt < $1.createdAt }
        persistToDisk()
        print("🔥🔥🔥 DEBUG: [OfflineOutbox] Queued \(entry.operation.rawValue) for \(entry.entityId) — \(entries.count) pending")
    }

    private func removePending(forEntityId entityId: String) {
        entries.removeAll {
            $0.entityId == entityId && (
                $0.operation == .saveBooking ||
                $0.operation == .saveManagerSiteBooking ||
                $0.operation == .saveMaterialItem
            )
        }
    }

    // MARK: - Persistence

    private func loadFromDisk() {
        if let data = UserDefaults.standard.data(forKey: storageKey + Self.keptKeySuffix),
           let decoded = try? decoder.decode([OfflineOutboxEntry].self, from: data) {
            kept = decoded
        }
        guard let data = UserDefaults.standard.data(forKey: storageKey),
              let decoded = try? decoder.decode([OfflineOutboxEntry].self, from: data) else {
            entries = []
            return
        }
        entries = decoded.sorted { $0.createdAt < $1.createdAt }
        print("🔥🔥🔥 DEBUG: [OfflineOutbox] Loaded \(entries.count) pending entries from disk")
    }

    private func persistToDisk() {
        guard let data = try? encoder.encode(entries) else { return }
        UserDefaults.standard.set(data, forKey: storageKey)
        if kept.isEmpty {
            UserDefaults.standard.removeObject(forKey: storageKey + Self.keptKeySuffix)
        } else if let keptData = try? encoder.encode(kept) {
            UserDefaults.standard.set(keptData, forKey: storageKey + Self.keptKeySuffix)
        }
        objectWillChange.send()
    }
}
