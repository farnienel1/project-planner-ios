//
//  SiteAuditOfflineStore.swift
//  Project Planner
//
//  Queues new site audits created offline until network is available: a job's, and a person's own (personal) ones.
//

import Foundation
import UIKit
import Combine
import FirebaseCore
import FirebaseAuth

/// A chosen sign-out stops site audit uploads still running (final review of #389 / #262, as web): it moves the
/// generation on; a sync pass and an upload watch started under an older generation stop at their next check.
final class SiteAuditUploadStop: @unchecked Sendable {
    static let shared = SiteAuditUploadStop()
    private let lock = NSLock()
    private var generation = 0

    var current: Int {
        lock.lock(); defer { lock.unlock() }
        return generation
    }

    func stop() {
        lock.lock(); generation += 1; lock.unlock()
    }

    func stopped(since start: Int) -> Bool { current != start }
}

/// A sync pass stopped by a chosen sign-out.
struct SiteAuditUploadsStopped: Error {}

struct PendingSiteAuditRecord: Codable, Identifiable {
    let id: UUID
    let organizationId: String
    /// `var`: each photo's remote URL is written back here as soon as its upload succeeds.
    var audit: SiteAudit
    /// Maps site-audit item id → JPEG filename in the pending folder.
    let localImageNames: [String: String]
    let createdAt: Date
    /// Failed sync passes that counted as tries (missing on records saved before this field: 0). Background timer
    /// passes never count. At `SiteAuditOfflineStore.maxAutoAttempts` the retry timer stops counting this audit;
    /// foreground, reconnect, Retry now and Sync now still try it, and Retry now / Sync now start the count again.
    var attemptCount: Int? = nil
    /// Changes each time the audit is queued again (an edit, or a draft submitted twice). A sync pass that saved an
    /// older copy leaves a newer one queued, and never writes an older pass's photo URL onto a newer copy.
    /// Missing on records saved before this field.
    var revision: UUID? = nil
    /// The last upload or save error, shown after "Submit & generate PDF" ("Not uploaded yet …").
    var lastError: String? = nil
    /// For a change to a saved audit: the audit as the form opened it, so only what was changed is written. Nil for a new
    /// audit and on records saved before this field, which are written whole.
    var opened: SiteAudit? = nil
}

/// Point 64: a personal site audit (RULEBOOK §26, seen by its owner only) made with no signal. It waits here with its photos
/// (`site_audit.submit`) and is sent as the person who made it, to the company it was made in.
struct PendingPersonalSiteAudit: Codable, Identifiable {
    struct Item: Codable {
        let id: String
        let title: String
        let location: String
        let comments: String
        let takenAtMs: Double
        /// Where the photo is stored, once it has been uploaded.
        var imagePath: String? = nil
    }

    let id: UUID
    let organizationId: String
    let ownerUserId: String
    let jobNumber: String
    let jobName: String
    let type: String
    let customTitle: String
    /// The audit's day (`yyyy-MM-dd`).
    let date: String
    let authorName: String
    var items: [Item]
    /// When it was made: the audit's created time, and part of its photos' names (the same on every try).
    let createdAtMs: Int64
    var attemptCount = 0
    var lastError: String? = nil
    /// True when Firestore already holds a save of it the server has not answered (`FirestoreWriteAck.TimedOut`): it can
    /// still arrive, so its photos are never taken away.
    var saveUnanswered: Bool? = nil

    /// `personalSiteAuditTitle(audit)`: "Site audit (General) · J-1042 Riverside Flats · 4 Nov".
    var title: String {
        CanonicalBusinessEngine.callJSON("personalSiteAuditTitle", arguments: [draft]) as? String ?? jobName
    }

    /// The draft the rulebook checks and turns into the saved fields (`personalSiteAuditValidationError`,
    /// `personalSiteAuditWriteFields`).
    var draft: [String: Any] {
        [
            "jobNumber": jobNumber,
            "jobName": jobName,
            "type": type,
            "customTitle": customTitle,
            "date": date,
            "authorName": authorName,
            "items": items.map { item -> [String: Any] in
                var row: [String: Any] = [
                    "id": item.id,
                    "title": item.title,
                    "location": item.location,
                    "comments": item.comments,
                    "takenAtMs": item.takenAtMs,
                ]
                if let imagePath = item.imagePath { row["imagePath"] = imagePath }
                return row
            },
        ]
    }
}

@MainActor
final class SiteAuditOfflineStore: ObservableObject {
    static let shared = SiteAuditOfflineStore()

    @Published private(set) var pending: [PendingSiteAuditRecord] = []
    /// Personal site audits waiting for a signal. A forced sign-out keeps them for the person who made them.
    @Published private(set) var pendingPersonal: [PendingPersonalSiteAudit] = []

    private let indexKey = "site_audit_offline_v1"
    private let folderName = "SiteAuditPending"
    private let personalIndexKey = "personal_site_audit_offline_v1"
    private let personalFolderName = "PersonalSiteAuditPending"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private init() {
        loadIndex()
    }

    var pendingCount: Int { pending.count + waitingPersonal.count }

    /// Who is signed in on this phone. Nil when nobody is, or before Firebase is ready.
    static var signedInUserId: () -> String? = { FirebaseApp.app() == nil ? nil : Auth.auth().currentUser?.uid }

    /// The signed-in person's own personal audits that wait; never those another account left on this phone.
    var waitingPersonal: [PendingPersonalSiteAudit] {
        guard !pendingPersonal.isEmpty, let userId = Self.signedInUserId() else { return [] }
        return pendingPersonal.filter { $0.ownerUserId == userId }
    }

    /// After this many failed uploads a queued audit no longer keeps the background retry timer alive.
    static let maxAutoAttempts = 5

    /// Queued audits the retry timer still retries on its own. With nobody signed in it keeps going for the personal ones, so
    /// they are sent once the person who made them signs back in.
    var retryableCount: Int {
        pending.filter { ($0.attemptCount ?? 0) < Self.maxAutoAttempts }.count
            + (Self.signedInUserId() == nil ? pendingPersonal : waitingPersonal).filter { $0.attemptCount < Self.maxAutoAttempts }.count
    }

    /// Audits a sync pass is uploading now. A second pass at the same time (sign-out "Sync now" beside a background
    /// pass) skips them. With each uploaded photo's URL saved back to the record as it succeeds, a later pass only
    /// uploads the photos that have not gone yet (a photo whose upload finished but whose URL was not saved, e.g. the
    /// app closed at that moment, can still go twice; the copy is unused).
    /// Published so "Submit & generate PDF" can show "Uploading photos…" while its audit is claimed.
    @Published private(set) var claimedAuditIds: Set<UUID> = []

    /// What to say of a change that was saved without the items a colleague took off meanwhile (`siteAuditDroppedItemsText`).
    @Published private(set) var droppedItemsText: [UUID: String] = [:]

    /// Why a change that left the queue was not saved (`removeRefusedChange`), for the page that follows it.
    @Published private(set) var refusedText: [UUID: String] = [:]

    /// The audit whose page after Submit is open (`follow`): that page says the reason.
    private var followedAuditId: UUID?
    /// The "Change not saved" message of the last refused change, and whose it is.
    private var saidRefusal: (id: UUID, message: String)?

    /// Audits being queued again right now (their photos are being written). A sync pass that finishes meanwhile
    /// leaves the old copy (and its folder) in place; the new copy replaces it a moment later.
    private var enqueuingAuditIds: Set<UUID> = []

    /// Moves on at every sign-out (`clearAll`). `enqueue` notes it before writing photos and refuses to add the audit
    /// if it moved meanwhile, so an audit queued just as one account was signed out is never uploaded later as the
    /// next account.
    private(set) var signOutEpoch = 0
    /// The same for personal audits, which a forced sign-out keeps.
    private var personalSignOutEpoch = 0

    /// Queuing was interrupted by a sign-out.
    struct SignedOutWhileQueuing: Error, LocalizedError {
        var errorDescription: String? { "You were signed out while this audit was being saved on the phone." }
    }

    #if DEBUG
    /// Tests only: runs after the photos are written and before the audit is added (a sign-out landing in the pause).
    static var testHookAfterPhotoWrite: (() -> Void)?
    #endif

    nonisolated static func enqueueStillValid(startEpoch: Int, currentEpoch: Int) -> Bool {
        startEpoch == currentEpoch
    }

    func isQueued(id: UUID) -> Bool {
        pending.contains { $0.id == id }
    }

    func attemptCount(id: UUID) -> Int {
        pending.first { $0.id == id }?.attemptCount ?? 0
    }

    func lastError(id: UUID) -> String? {
        pending.first { $0.id == id }?.lastError
    }

    /// Queuing an audit again (an edit, or a draft submitted twice) while an older copy is still queued: an item
    /// whose photo is the same one (same item, same capture time) keeps the URL the older copy already uploaded, so
    /// that photo is not uploaded again.
    static func carryingUploadedPhotoURLs(into audit: SiteAudit, from older: SiteAudit?) -> SiteAudit {
        guard let older else { return audit }
        let uploaded = Dictionary(older.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var next = audit
        for index in next.items.indices where next.items[index].imageURL == nil {
            let item = next.items[index]
            guard let previous = uploaded[item.id],
                  let url = previous.imageURL, !url.isEmpty,
                  previous.imageCapturedAt == item.imageCapturedAt else { continue }
            next.items[index].imageURL = url
        }
        return next
    }

    /// After a pass saved the copy it read: remove it only if nobody queued a newer copy meanwhile.
    nonisolated static func shouldRemoveAfterSync(currentRevision: UUID??, syncedRevision: UUID?) -> Bool {
        guard let currentRevision else { return false } // already removed
        return currentRevision == syncedRevision
    }

    func claimAuditForSync(id: UUID) -> Bool {
        claimedAuditIds.insert(id).inserted
    }

    func releaseAuditClaim(id: UUID) {
        claimedAuditIds.remove(id)
    }

    /// Retry now / Sync now: every queued audit starts its tries again.
    func resetAttempts() {
        if pendingPersonal.contains(where: { $0.attemptCount > 0 }) {
            for index in pendingPersonal.indices { pendingPersonal[index].attemptCount = 0 }
            persistPersonalIndex()
        }
        guard pending.contains(where: { ($0.attemptCount ?? 0) > 0 }) else { return }
        for index in pending.indices { pending[index].attemptCount = 0 }
        persistIndex()
    }

    private func recordUploadedPhoto(auditId: UUID, revision: UUID?, itemId: UUID, url: String) {
        guard let index = pending.firstIndex(where: { $0.id == auditId }),
              pending[index].revision == revision,
              let item = pending[index].audit.items.firstIndex(where: { $0.id == itemId }) else { return }
        pending[index].audit.items[item].imageURL = url
        persistIndex()
    }

    /// The page after Submit of `id` opened (nil: closed). Its change may have been refused before the page was there: the
    /// reason is then on the page, and no longer in the message.
    func follow(_ id: UUID?) {
        followedAuditId = id
        guard let id, let said = saidRefusal, said.id == id,
              OfflineOutboxStore.shared.lastRefusalMessage == said.message else { return }
        OfflineOutboxStore.shared.lastRefusalMessage = nil
    }

    /// A change to a saved audit that can never be saved is final, as every refused change (RULEBOOK §2): it leaves the queue
    /// and is said once, in the same "Change not saved" message, or on its page after Submit while that is open (`follow`).
    /// False: another failure, or a newer copy waits.
    func removeRefusedChange(_ record: PendingSiteAuditRecord, error: Error) -> Bool {
        guard record.opened != nil, let reason = SiteAuditEditSave.finalRefusal(error),
              !enqueuingAuditIds.contains(record.id),
              Self.shouldRemoveAfterSync(
                  currentRevision: pending.first(where: { $0.id == record.id }).map(\.revision), syncedRevision: record.revision
              ) else { return false }
        let title = record.audit.customTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = title.isEmpty ? "Site audit, \(record.audit.projectName)" : title
        refusedText[record.id] = reason
        remove(id: record.id)
        guard followedAuditId != record.id else { return true }
        let message = "\(name): \(reason)"
        saidRefusal = (record.id, message)
        OfflineOutboxStore.shared.lastRefusalMessage = message
        return true
    }

    private func recordFailure(id: UUID, message: String, countsAsAttempt: Bool) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        if countsAsAttempt {
            pending[index].attemptCount = (pending[index].attemptCount ?? 0) + 1
        }
        pending[index].lastError = message
        persistIndex()
    }

    /// Queues the audit with its photos written to disk as JPEGs (off the main thread), so "Submit & generate PDF"
    /// can show the PDF straight away and upload in the background (owner decision 12 Nov, item 5a). Only the photos
    /// of items with no `imageURL` are written: an edit keeps the URL of every photo it did not change. When this
    /// returns, the audit survives the app closing.
    func enqueue(
        audit: SiteAudit,
        organizationId: String,
        draftItems: [SiteAuditDraftItem],
        opened: SiteAudit? = nil
    ) async throws {
        let startEpoch = signOutEpoch
        enqueuingAuditIds.insert(audit.id)
        defer { enqueuingAuditIds.remove(audit.id) }
        let queued = Self.carryingUploadedPhotoURLs(into: audit, from: pending.first { $0.id == audit.id }?.audit)
        droppedItemsText[audit.id] = nil
        refusedText[audit.id] = nil
        let revision = UUID()
        // Each copy writes its photos into its own sub-folder, so a copy that fails half way never leaves files
        // mixed with an older copy's, and its own files are removed.
        let folder = try pendingFolder(for: queued.id).appendingPathComponent(revision.uuidString, isDirectory: true)
        let needsUpload = Set(queued.items.filter { $0.imageURL == nil }.map(\.id))
        let photos: [(UUID, UIImage)] = draftItems.compactMap { draft in
            guard needsUpload.contains(draft.id), let image = draft.image else { return nil }
            return (draft.id, image)
        }
        let imageNames: [String: String]
        do {
            imageNames = try await Task.detached(priority: .userInitiated) {
                try Self.writeJPEGs(photos, to: folder, prefix: revision.uuidString)
            }.value
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        #if DEBUG
        Self.testHookAfterPhotoWrite?()
        #endif
        guard Self.enqueueStillValid(startEpoch: startEpoch, currentEpoch: signOutEpoch) else {
            // Signed out while the photos were being written: drop them, never add this account's audit back.
            try? FileManager.default.removeItem(at: pendingFolderURL(for: queued.id))
            throw SignedOutWhileQueuing()
        }
        pending.removeAll { $0.id == queued.id }
        pending.append(
            PendingSiteAuditRecord(
                id: queued.id,
                organizationId: organizationId,
                audit: queued,
                localImageNames: imageNames,
                createdAt: Date(),
                attemptCount: 0,
                revision: revision,
                opened: opened
            )
        )
        persistIndex()
    }

    /// File names are relative to the audit's pending folder (`<revision>/<item>.jpg`).
    nonisolated private static func writeJPEGs(_ photos: [(UUID, UIImage)], to folder: URL, prefix: String) throws -> [String: String] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var imageNames: [String: String] = [:]
        for (itemId, image) in photos {
            guard let data = SiteAuditMediaProcessor.preparedForUpload(image).jpegData(compressionQuality: 0.82) else { continue }
            let fileName = "\(itemId.uuidString).jpg"
            try data.write(to: folder.appendingPathComponent(fileName), options: .atomic)
            imageNames[itemId.uuidString] = "\(prefix)/\(fileName)"
        }
        return imageNames
    }

    func remove(id: UUID) {
        pending.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: pendingFolderURL(for: id))
        persistIndex()
    }

    /// The uploaded photo URLs a chosen sign-out deletes: every photo a queued audit already uploaded, except for an
    /// audit whose document is saved (its photos are in use) or whose state could not be checked (kept for recovery).
    nonisolated static func photoURLsToDeleteOnChosenSignOut(
        _ records: [PendingSiteAuditRecord],
        savedOrUnknownAuditIds: Set<UUID>
    ) -> [String] {
        records
            .filter { !savedOrUnknownAuditIds.contains($0.audit.id) }
            .flatMap { record in record.audit.items.compactMap { item in
                guard let url = item.imageURL, !url.isEmpty else { return nil }
                return url
            } }
    }

    /// A sign-out the person chose (final review of #389 / #262, as web): stops audits still uploading, waits for the
    /// pass to stop (bounded), then deletes the photos they already uploaded as Discard does — the security rules
    /// allow it only inside the uploader's §24 undo window, and never for an audit already saved. Runs while still
    /// signed in; `clearAll` then removes the queue. A forced sign-out never comes here.
    func stopUploadsAndDiscardPhotosForChosenSignOut(firebaseBackend: FirebaseBackend, waitSeconds: TimeInterval = 10) async {
        guard !pending.isEmpty || !waitingPersonal.isEmpty else { return }
        SiteAuditUploadStop.shared.stop()
        let deadline = Date().addingTimeInterval(waitSeconds)
        while !claimedAuditIds.isEmpty, Date() < deadline {
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        let records = pending
        var keep: Set<UUID> = []
        for record in records where record.audit.items.contains(where: { !($0.imageURL ?? "").isEmpty }) {
            if await firebaseBackend.siteAuditDocumentExistsOnServer(id: record.audit.id, organizationId: record.organizationId) != false {
                keep.insert(record.audit.id)
            }
        }
        let urls = Self.photoURLsToDeleteOnChosenSignOut(records, savedOrUnknownAuditIds: keep)
        await firebaseBackend.deleteUploadedSiteAuditPhotos(urls)
        for audit in waitingPersonal {
            let paths = audit.items.compactMap(\.imagePath)
            // Kept too when it is saved already, when its save is still on its way, or when that could not be checked.
            guard !paths.isEmpty, audit.saveUnanswered != true, (try? await firebaseBackend.personalSiteAuditSavedOnServer(audit, countingHeldSave: true)) == false else { continue }
            await firebaseBackend.discardPersonalSiteAuditPhotos(paths, organizationId: audit.organizationId)
        }
    }

    /// Sign-out: every queued audit and its photos are removed, so the next account on this phone never uploads
    /// (or sees) them (security audit M6). Personal audits are only ever sent and listed for the person who made them:
    /// a forced sign-out keeps them until that person signs back in, a chosen one removes `userId`'s (RULEBOOK §29).
    func clearAll(keepPersonalAudits: Bool = false, ofUserId userId: String? = nil) {
        signOutEpoch += 1
        if !keepPersonalAudits {
            personalSignOutEpoch += 1
            for audit in pendingPersonal where userId == nil || audit.ownerUserId == userId { removePersonal(id: audit.id) }
        }
        for record in pending {
            try? FileManager.default.removeItem(at: pendingFolderURL(for: record.id))
        }
        try? FileManager.default.removeItem(
            at: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent(folderName, isDirectory: true)
        )
        pending = []
        droppedItemsText = [:]
        refusedText = [:]
        UserDefaults.standard.removeObject(forKey: indexKey)
        objectWillChange.send()
    }

    func image(for record: PendingSiteAuditRecord, itemId: UUID) -> UIImage? {
        guard let fileName = record.localImageNames[itemId.uuidString] else { return nil }
        let url = pendingFolderURL(for: record.id).appendingPathComponent(fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return UIImage(data: data)
    }

    /// `countsAsAttempt` false for a background timer pass: a failure is not counted as a try.
    func syncPending(firebaseBackend: FirebaseBackend, countsAsAttempt: Bool = true) async {
        await syncPendingJobAudits(firebaseBackend: firebaseBackend, countsAsAttempt: countsAsAttempt)
        await syncPendingPersonal(firebaseBackend: firebaseBackend, countsAsAttempt: countsAsAttempt)
    }

    private func syncPendingJobAudits(firebaseBackend: FirebaseBackend, countsAsAttempt: Bool) async {
        guard !pending.isEmpty else { return }
        let queue = pending.map(\.id)
        let stopGeneration = SiteAuditUploadStop.shared.current
        for recordId in queue {
            if SiteAuditUploadStop.shared.stopped(since: stopGeneration) { return }
            // The record as it is now (photo URLs saved by an earlier pass included), not a stale copy.
            guard let record = pending.first(where: { $0.id == recordId }), claimAuditForSync(id: recordId) else { continue }
            defer { releaseAuditClaim(id: recordId) }
            do {
                var items: [SiteAuditItem] = []
                for (index, item) in record.audit.items.enumerated() {
                    if SiteAuditUploadStop.shared.stopped(since: stopGeneration) { throw SiteAuditUploadsStopped() }
                    var remoteURL = item.imageURL
                    if remoteURL == nil,
                       let fileName = record.localImageNames[item.id.uuidString],
                       let image = UIImage(contentsOfFile: pendingFolderURL(for: record.id).appendingPathComponent(fileName).path) {
                        // The queued copy's own created time plus the item's place: unique per photo, stable on retry
                        // (a re-queued copy has a new created time, so it never reuses an older copy's names).
                        remoteURL = try await firebaseBackend.uploadSiteAuditImage(
                            image,
                            auditId: record.audit.id,
                            organizationId: record.organizationId,
                            createdAtMs: Int64((record.createdAt.timeIntervalSince1970 * 1000).rounded(.down)),
                            index: index
                        )
                        if let remoteURL {
                            recordUploadedPhoto(auditId: record.id, revision: record.revision, itemId: item.id, url: remoteURL)
                        }
                    }
                    items.append(SiteAuditItem(
                        id: item.id,
                        title: item.title,
                        location: item.location,
                        assignee: item.assignee,
                        comments: item.comments,
                        annotations: item.annotations,
                        imageURL: remoteURL,
                        imageCapturedAt: item.imageCapturedAt,
                        createdAt: item.createdAt
                    ))
                }
                var audit = record.audit
                audit.items = items
                if SiteAuditUploadStop.shared.stopped(since: stopGeneration) { throw SiteAuditUploadsStopped() }
                let dropped = try await firebaseBackend.saveSiteAudit(
                    audit, organizationId: record.organizationId, opened: record.opened
                )
                droppedItemsText[record.id] = dropped
                // A copy queued while this pass ran (an edit) stays queued for the next pass.
                if !enqueuingAuditIds.contains(record.id), Self.shouldRemoveAfterSync(
                    currentRevision: pending.first(where: { $0.id == record.id }).map(\.revision),
                    syncedRevision: record.revision
                ) {
                    // Saved: the draft kept as a backup since Submit is no longer needed (owner decision 12 Nov).
                    // Removed first, so the Drafts list never shows it as "not uploaded" in between.
                    let savedId = record.id
                    await Task.detached(priority: .utility) { SiteAuditDraftStore.shared.deleteSubmittedDraft(id: savedId) }.value
                    SiteAuditDraftNotifications.postChanged()
                    // Checked again: a new copy may have been queued while the draft was being removed.
                    if !enqueuingAuditIds.contains(record.id), Self.shouldRemoveAfterSync(
                        currentRevision: pending.first(where: { $0.id == record.id }).map(\.revision),
                        syncedRevision: record.revision
                    ) {
                        remove(id: record.id)
                    }
                }
            } catch {
                if removeRefusedChange(record, error: error) { continue }
                recordFailure(id: record.id, message: error.localizedDescription, countsAsAttempt: countsAsAttempt)
                print("🔥🔥🔥 DEBUG: [SiteAuditOffline] Sync failed for \(record.id): \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Personal site audits (point 64)

    /// Keeps a personal audit on this phone with its photos (`photos[n]` is the photo of `audit.items[n]`), written off the
    /// main thread. When this returns, the audit survives the app closing.
    func enqueuePersonal(_ audit: PendingPersonalSiteAudit, photos: [Data]) async throws {
        let startEpoch = personalSignOutEpoch
        let folder = personalFolderURL(for: audit.id)
        do {
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                for (index, photo) in photos.enumerated() {
                    try photo.write(to: folder.appendingPathComponent("\(index).jpg"), options: .atomic)
                }
            }.value
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        guard Self.enqueueStillValid(startEpoch: startEpoch, currentEpoch: personalSignOutEpoch) else {
            try? FileManager.default.removeItem(at: folder)
            throw SignedOutWhileQueuing()
        }
        pendingPersonal.removeAll { $0.id == audit.id }
        pendingPersonal.append(audit)
        persistPersonalIndex()
    }

    /// Sends the signed-in person's waiting personal audits, each to the company it was made in. A photo that has gone is
    /// not sent again; an audit that did not go stays with the reason.
    private func syncPendingPersonal(firebaseBackend: FirebaseBackend, countsAsAttempt: Bool) async {
        guard !pendingPersonal.isEmpty, let userId = firebaseBackend.payeClaimsUid else { return }
        let stopGeneration = SiteAuditUploadStop.shared.current
        for auditId in pendingPersonal.filter({ $0.ownerUserId == userId }).map(\.id) {
            if SiteAuditUploadStop.shared.stopped(since: stopGeneration) { return }
            guard var audit = pendingPersonal.first(where: { $0.id == auditId }), claimAuditForSync(id: auditId) else { continue }
            defer { releaseAuditClaim(id: auditId) }
            do {
                for index in audit.items.indices where audit.items[index].imagePath == nil {
                    if SiteAuditUploadStop.shared.stopped(since: stopGeneration) { throw SiteAuditUploadsStopped() }
                    let photo = try Data(contentsOf: personalFolderURL(for: auditId).appendingPathComponent("\(index).jpg"))
                    let path = try await firebaseBackend.uploadPersonalSiteAuditPhoto(
                        auditId: auditId.uuidString, jpegData: photo, createdAtMs: audit.createdAtMs, index: index, kept: audit
                    )
                    audit.items[index].imagePath = path
                    if let row = pendingPersonal.firstIndex(where: { $0.id == auditId }) {
                        pendingPersonal[row].items[index].imagePath = path
                        persistPersonalIndex()
                    }
                }
                if SiteAuditUploadStop.shared.stopped(since: stopGeneration) { throw SiteAuditUploadsStopped() }
                try await firebaseBackend.saveKeptPersonalSiteAudit(audit)
                removePersonal(id: auditId)
            } catch {
                recordPersonalFailure(id: auditId, error: error, countsAsAttempt: countsAsAttempt)
            }
        }
    }

    /// Why a waiting personal audit did not go. No answer from the server is not a refusal: the next try finds it saved, or
    /// saves it again under the same id.
    func recordPersonalFailure(id: UUID, error: Error, countsAsAttempt: Bool) {
        guard let row = pendingPersonal.firstIndex(where: { $0.id == id }) else { return }
        if FirestoreWriteAck.isPendingInSDK(error) {
            pendingPersonal[row].saveUnanswered = true
            pendingPersonal[row].lastError = nil
        } else {
            if countsAsAttempt { pendingPersonal[row].attemptCount += 1 }
            pendingPersonal[row].lastError = error.localizedDescription
            // Refused (permission denied): the server has answered everything Firestore held for it.
            if BookingWritePatch.firestoreErrorCode(error) == 7 { pendingPersonal[row].saveUnanswered = nil }
        }
        persistPersonalIndex()
    }

    /// The signed-in person's waiting audits of the open company, less those already in the list of saved ones
    /// (`listedIds`): one whose save Firestore holds is there too.
    func waitingPersonalToList(organizationId: String, listedIds: [String]) -> [PendingPersonalSiteAudit] {
        waitingPersonal.filter {
            organizationIdsMatch($0.organizationId, organizationId) && !listedIds.contains($0.id.uuidString)
        }
    }

    private func removePersonal(id: UUID) {
        pendingPersonal.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: personalFolderURL(for: id))
        persistPersonalIndex()
    }

    private func personalFolderURL(for auditId: UUID) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(personalFolderName, isDirectory: true)
            .appendingPathComponent(auditId.uuidString, isDirectory: true)
    }

    private func persistPersonalIndex() {
        guard let data = try? encoder.encode(pendingPersonal) else { return }
        UserDefaults.standard.set(data, forKey: personalIndexKey)
    }

    private func pendingFolderURL(for auditId: UUID) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(folderName, isDirectory: true)
            .appendingPathComponent(auditId.uuidString, isDirectory: true)
    }

    private func pendingFolder(for auditId: UUID) throws -> URL {
        let url = pendingFolderURL(for: auditId)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func loadIndex() {
        if let data = UserDefaults.standard.data(forKey: personalIndexKey),
           let decoded = try? decoder.decode([PendingPersonalSiteAudit].self, from: data) {
            pendingPersonal = decoded
        }
        guard let data = UserDefaults.standard.data(forKey: indexKey),
              let decoded = try? decoder.decode([PendingSiteAuditRecord].self, from: data) else {
            pending = []
            return
        }
        pending = decoded.sorted { $0.createdAt < $1.createdAt }
    }

    private func persistIndex() {
        guard let data = try? encoder.encode(pending) else { return }
        UserDefaults.standard.set(data, forKey: indexKey)
        objectWillChange.send()
    }
}
