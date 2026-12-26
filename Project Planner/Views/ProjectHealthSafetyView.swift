import SwiftUI
import FirebaseFirestore
import PencilKit
import Combine
import UIKit
import PDFKit
import UniformTypeIdentifiers
import FirebaseAuth

private enum HSManagerTab: String, CaseIterable, Identifiable {
    case hub = "Hub"
    case library = "Library"
    case tracking = "Tracking"
    case rams = "RAMS"
    case other = "Other"
    var id: String { rawValue }
}

private enum HSOperativeTab: String, CaseIterable, Identifiable {
    case toolbox = "Toolbox"
    case rams = "RAMS"
    case other = "Other"
    var id: String { rawValue }
}

/// Signing a talk and reminding about it, apart from the screen so it can be tested.
@MainActor
enum ToolboxTalkSigning {
    /// The rows one signature signs: every row of the person on this talk still to sign, whichever of their ids it is under
    /// (web `signToolboxTalk`); a row already signed keeps its signature. Their first row when none is left to sign.
    static func rowsToSign(_ signatures: [HSToolboxSignature], issueId: String, myIdKeys: Set<String>) -> [Int] {
        let own = signatures.indices.filter {
            signatures[$0].issueId == issueId && myIdKeys.contains(ProjectHealthSafetyViewModel.idKey(signatures[$0].userId))
        }
        let unsigned = own.filter { signatures[$0].status != .signed }
        return unsigned.isEmpty ? Array(own.prefix(1)) : unsigned
    }

    /// What "Remind pending" says when it has ended; nil when it was not saved (`errorMessage` says why). Point 150: only
    /// the sender's own row left is nobody to remind.
    static func reminderMessage(reminded: Int, told: Int, saved: Bool) -> String? {
        if reminded == 0 || (saved && told == 0) { return "No pending recipients to remind." }
        return saved ? "Toolbox Reminder Sent." : nil
    }
}

@MainActor
private final class ProjectHealthSafetyViewModel: ObservableObject {
    /// The job's health & safety as stored. `data.talks` holds only talks issued or uploaded on this job.
    @Published var data: HSProjectSafetyData = .empty
    /// The talks the screens list (`ToolboxTalkLibrary.listed`): never saved.
    @Published private(set) var libraryTalks: [HSToolboxTalk] = []
    /// The order they are listed in, and the job's own talks it was worked out for.
    @Published private(set) var libraryOrder = RulebookToolboxOrder()
    private var orderedOwnTalks: [HSToolboxTalk] = []
    @Published var isLoading = false
    @Published var errorMessage: String?
    /// Signatures made on this device while offline that the server does not have yet (`PendingToolboxSignature.key`).
    @Published var pendingSyncSignatureKeys: Set<String> = []
    /// Whether the device was online at the last load (decides what a pending signature's loaded copy means).
    var lastKnownOnline = true

    let project: Project
    private var didInitialLoad = false

    init(project: Project) {
        self.project = project
    }

    func loadIfNeeded(firebaseBackend: FirebaseBackend, userStore: UserStore) async {
        guard !didInitialLoad else { return }
        guard organizationId(firebaseBackend: firebaseBackend, userStore: userStore) != nil else { return }
        didInitialLoad = true
        await load(firebaseBackend: firebaseBackend, userStore: userStore)
    }

    func load(firebaseBackend: FirebaseBackend, userStore: UserStore) async {
        guard let orgId = organizationId(firebaseBackend: firebaseBackend, userStore: userStore) else {
            errorMessage = "Organization is unavailable."
            return
        }
        lastOrganizationId = orgId
        isLoading = true
        defer { isLoading = false }
        do {
            // Opening the screen saves nothing (RULEBOOK §1, 1.162.0 §39): the built-in talks are only listed.
            data = try await firebaseBackend.loadHealthSafetyData(project: project, organizationId: orgId)
            libraryTalks = ToolboxTalkLibrary.listed(stored: data.talks)
            updateLibraryOrder()
            applyPendingSignatures(organizationId: orgId)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// RULEBOOK 1.162.0 §39 `toolboxTalkPicker`, asked again only when the job's own talks changed.
    private func updateLibraryOrder() {
        guard libraryOrder.position.isEmpty || data.talks != orderedOwnTalks else { return }
        orderedOwnTalks = data.talks
        libraryOrder = CanonicalBusinessEngine.toolboxTalkOrder(data.talks.map { talk in
            (id: talk.id, title: talk.displayTitle, trade: ToolboxTalkLibrary.sectionTrade(talk), uploaded: talk.source == .uploaded)
        })
    }

    /// Lays this device's offline signatures over the loaded copy (`PendingToolboxSignatureRules.overlay`): one queued
    /// here is never shown unsigned while offline; once the server copy shows it, the entry is dropped; one the server
    /// never got is dropped and the person is asked to sign again.
    private func applyPendingSignatures(organizationId: String) {
        let store = PendingToolboxSignatureStore.shared
        let pending = store.entries(organizationId: organizationId, jobId: project.documentId)
        guard !pending.isEmpty else {
            pendingSyncSignatureKeys = []
            return
        }
        let overlay = PendingToolboxSignatureRules.overlay(loaded: data.signatures, pending: pending, isOnline: lastKnownOnline)
        store.remove(keys: overlay.confirmed.union(overlay.lost))
        data.signatures = overlay.signatures
        pendingSyncSignatureKeys = overlay.stillPending
        recalculateIssueStatuses()
        if !overlay.lost.isEmpty {
            errorMessage = "A signature you made while offline did not reach the server. Please sign again."
        }
    }

    func isPendingSync(_ signature: HSToolboxSignature) -> Bool {
        guard let orgId = lastOrganizationId else { return false }
        return pendingSyncSignatureKeys.contains(
            PendingToolboxSignature.key(organizationId: orgId, jobId: project.documentId, issueId: signature.issueId, userId: signature.userId)
        )
    }

    private var lastOrganizationId: String?

    /// The id of the last issue `issueTalk` created (`toolbox_talk_issued` names it).
    var lastIssuedIssueId: String?

    /// Returns whether the issue was saved; nil when nothing was written (no recipients).
    @discardableResult
    func issueTalk(
        talk: HSToolboxTalk,
        weekCommencing: Date,
        recipients: [String],
        issuedByUserId: String,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore
    ) async -> Bool? {
        guard !recipients.isEmpty else { return nil }
        // Date on the issue sheet is the talk date, not a hidden schedule. Issued talks
        // must appear in Tracking immediately — matching how managers expect the flow.
        let issueId = UUID().uuidString
        lastIssuedIssueId = issueId
        let issue = HSToolboxIssue(
            id: issueId,
            projectId: project.id,
            talkId: talk.id,
            weekCommencing: weekCommencing,
            issuedByUserId: issuedByUserId,
            issuedAt: Date(),
            publishAt: nil,
            recipientUserIds: recipients,
            status: .awaiting
        )
        data.issues.insert(issue, at: 0)
        // A job stores a talk when it is issued there, so its name and text stay with it.
        if !data.talks.contains(where: { $0.id == talk.id }) { data.talks.append(talk) }
        for userId in recipients {
            data.signatures.insert(
                HSToolboxSignature(
                    id: UUID().uuidString,
                    issueId: issueId,
                    userId: userId,
                    status: .pending,
                    readConfirmed: false,
                    signatureImageBase64: nil,
                    signedAt: nil,
                    reminderSentAt: nil
                ),
                at: 0
            )
        }
        recalculateIssueStatuses()
        let change = RulebookToolboxChange.issue(
            issueId: issueId,
            talk: firebaseBackend.hsTalkMap(talk),
            weekCommencing: weekCommencing,
            recipientUserIds: recipients,
            issuer: userStore.currentUser.map { RulebookPeople.person($0) } ?? ["id": issuedByUserId],
            job: toolboxJob(userStore: userStore),
            now: issue.issuedAt,
            timeZone: OrganizationRulebookContext.timeZoneIdentifier
        )
        return await saveToolboxChange(change, issueId: issueId, firebaseBackend: firebaseBackend, userStore: userStore)?.saved
    }

    /// Returns whether the upload and the save went through.
    @discardableResult
    func addUploadedTalk(
        title: String,
        trade: String,
        purpose: String,
        keyPoints: [String],
        localFileURL: URL?,
        originalFileName: String?,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore
    ) async -> Bool {
        let normalizedTrade = trade.trimmingCharacters(in: .whitespacesAndNewlines)
        let isGeneral = normalizedTrade.caseInsensitiveCompare("General") == .orderedSame
        var uploadedURL: String?
        let persisted = localFileURL.flatMap { HSImportedFile.persist($0) }
        let fileURL = persisted?.url ?? localFileURL
        let fileName = persisted?.name ?? originalFileName ?? localFileURL?.lastPathComponent
        if let fileURL,
           let orgId = organizationId(firebaseBackend: firebaseBackend, userStore: userStore) {
            do {
                uploadedURL = try await firebaseBackend.uploadHealthSafetyFile(
                    fileURL,
                    organizationId: orgId,
                    projectId: project.id,
                    category: StorageUploadPolicy.healthSafetyTalksFolder,
                    fileName: fileName ?? fileURL.lastPathComponent
                )
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
        }
        if localFileURL != nil && uploadedURL == nil {
            errorMessage = "Couldn’t upload the toolbox talk file. Check your connection and try again."
            return false
        }
        let upload = HealthSafetyUpload.talk(
            id: "TBT-UP-\(UUID().uuidString.prefix(8))",
            title: title,
            category: (isGeneral ? HSToolboxTalkCategory.general : .trade).rawValue,
            general: isGeneral,
            trades: isGeneral ? [] : [normalizedTrade],
            purpose: purpose,
            keyPoints: keyPoints,
            ownerOrganizationId: organizationId(firebaseBackend: firebaseBackend, userStore: userStore),
            fileURL: uploadedURL,
            now: Date()
        )
        return await saveUpload(upload, firebaseBackend: firebaseBackend, userStore: userStore)
    }

    /// Puts one upload on screen as the job will store it, then saves it. The save builds the row again from the list as
    /// it is stored then, so a RAMS another phone added with the same title is counted in its version.
    private func saveUpload(
        _ upload: HealthSafetyUpload,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore
    ) async -> Bool {
        let listed: [[String: Any]]
        switch upload.kind {
        case .rams: listed = data.ramsDocuments.map { ["id": $0.id, "title": $0.title, "version": $0.version] }
        case .otherDocument: listed = data.otherDocuments.map { ["id": $0.id, "title": $0.title] }
        case .talk: listed = data.talks.map { ["id": $0.id, "title": $0.title] }
        }
        guard let answer = CanonicalBusinessEngine.healthSafetyUploadRow(upload, stored: listed), let row = answer,
              let new = FirebaseBackend.healthSafetyData(
                  fromStored: [upload.kind.field: [row]], jobId: project.documentId, fallbackProjectId: project.id
              ) else {
            errorMessage = CanonicalWriteUnavailableError(function: upload.kind.function).localizedDescription
            return false
        }
        data.ramsDocuments.insert(contentsOf: new.ramsDocuments, at: 0)
        data.otherDocuments.insert(contentsOf: new.otherDocuments, at: 0)
        data.talks.insert(contentsOf: new.talks, at: 0)
        libraryTalks.insert(contentsOf: new.talks, at: 0)
        updateLibraryOrder()
        return await saveChange(.upload(upload), firebaseBackend: firebaseBackend, userStore: userStore)
    }

    /// Saves the signature first and shows it as signed only once the save succeeded, so a failed save never leaves a
    /// signature on screen that is not stored. The signer's own row is found under every id they go by, without case
    /// (`myIdKeys`, rulebook §1 / `personIdSet`). Returns whether it was saved.
    @discardableResult
    func signTalk(
        issueId: String,
        userId: String,
        myIdKeys: Set<String> = [],
        readConfirmed: Bool,
        signatureImageBase64: String,
        isOnline: Bool = true,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore
    ) async -> Bool {
        // RULEBOOK §2: signing is online only unless `OFFLINE_ACTIONS` lists `health_safety.sign_toolbox_talk`.
        // Offline and not allowed: refuse before anything is shown signed (before 26 Nov the awaited write never
        // returned offline, so the screen kept the talk unsigned).
        guard isOnline || OfflinePolicy.isEnabled(.signToolboxTalk, isOnline: false) else {
            errorMessage = Self.offlineSignRefusedMessage
            return false
        }
        let keys: Set<String> = myIdKeys.isEmpty ? Set([Self.idKey(userId)]) : myIdKeys
        var signatures = data.signatures
        let now = Date()
        // Point 94: somebody on the talk under two logins signs once, and every row of theirs is signed.
        var rows = ToolboxTalkSigning.rowsToSign(signatures, issueId: issueId, myIdKeys: keys)
        for idx in rows {
            signatures[idx].readConfirmed = readConfirmed
            signatures[idx].status = .signed
            signatures[idx].signatureImageBase64 = signatureImageBase64
            signatures[idx].signedAt = now
        }
        if rows.isEmpty {
            rows = [0]
            signatures.insert(
                HSToolboxSignature(
                    id: UUID().uuidString,
                    issueId: issueId,
                    userId: userId,
                    status: .signed,
                    readConfirmed: readConfirmed,
                    signatureImageBase64: signatureImageBase64,
                    signedAt: now,
                    reminderSentAt: nil
                ),
                at: 0
            )
        }
        let signature = signatures[rows[0]]
        let others = rows.dropFirst().map { signatures[$0] }
        // RULEBOOK 1.8.0 §1: the signature is its own per-signer write (`healthSafetySignatureWriteFields`), so a
        // colleague signing at the same moment is never overwritten; only the issue statuses are saved as a list, over
        // the talks as they are stored now.
        guard let orgId = organizationId(firebaseBackend: firebaseBackend, userStore: userStore) else {
            errorMessage = "Your signature was not saved: the organisation is not available. Try again."
            return false
        }
        if !isOnline {
            return queueOfflineSignature(signature, also: others, signatures: signatures, organizationId: orgId,
                                         firebaseBackend: firebaseBackend, userStore: userStore)
        }
        do {
            try await firebaseBackend.saveHealthSafetySignature(signature, also: others, project: project, organizationId: orgId)
        } catch {
            errorMessage = "Your signature was not saved. \(error.localizedDescription) Try again."
            return false
        }
        data.signatures = signatures
        recalculateIssueStatuses()
        await saveChange(.issueStatuses, firebaseBackend: firebaseBackend, userStore: userStore)
        return true
    }

    static let offlineSignRefusedMessage = "Connect to the internet to sign. Your signature was not saved."
    static let pendingSyncLabel = "Signed — will sync when online"

    /// Offline (only when the rulebook allows it): the signature write goes into Firestore's own queue without waiting,
    /// is kept on this device until the server has it, and shows signed with "will sync when online". The issue
    /// statuses are saved once the server confirms the signature.
    private func queueOfflineSignature(
        _ signature: HSToolboxSignature,
        also others: [HSToolboxSignature],
        signatures: [HSToolboxSignature],
        organizationId orgId: String,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore
    ) -> Bool {
        let entries = ([signature] + others).map {
            PendingToolboxSignature(organizationId: orgId, jobId: project.documentId, signature: $0, queuedAt: Date())
        }
        let keys = Set(entries.map(\.key))
        // Stored before the write is queued, so a confirmation can never arrive before the entries exist.
        for entry in entries { PendingToolboxSignatureStore.shared.add(entry) }
        do {
            try firebaseBackend.queueHealthSafetySignature(signature, also: others, project: project, organizationId: orgId) { [weak self] error in
                guard let self else {
                    // The screen has closed: the next open reconciles the entry with the server copy.
                    if error == nil { PendingToolboxSignatureStore.shared.remove(keys: keys) }
                    return
                }
                PendingToolboxSignatureStore.shared.remove(keys: keys)
                self.pendingSyncSignatureKeys.subtract(keys)
                if let error {
                    self.errorMessage = "Your signature made offline was not saved. \(error.localizedDescription) Please sign again."
                    Task { await self.load(firebaseBackend: firebaseBackend, userStore: userStore) }
                } else {
                    Task { await self.saveChange(.issueStatuses, firebaseBackend: firebaseBackend, userStore: userStore) }
                }
            }
        } catch {
            PendingToolboxSignatureStore.shared.remove(keys: keys)
            errorMessage = "Your signature was not saved. \(error.localizedDescription) Try again."
            return false
        }
        lastOrganizationId = orgId
        pendingSyncSignatureKeys.formUnion(keys)
        data.signatures = signatures
        recalculateIssueStatuses()
        return true
    }

    /// An id compared without case or spaces (rulebook §1 `normalizeDocumentId`).
    static func idKey(_ id: String) -> String {
        id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// `reminded`: the people still to sign (0: nothing written). `told`: how many of them get a notice, never the sender.
    /// `saved`: the reminder was stored; only then is anyone told. RULEBOOK 1.152.0 §39 `toolboxTalkReminder`: the stamp never touches a person's signature, so somebody who
    /// signed since this screen loaded stays signed.
    func sendReminder(issueId: String, firebaseBackend: FirebaseBackend, userStore: UserStore) async -> (reminded: Int, told: Int, saved: Bool) {
        guard let issue = data.issues.first(where: { $0.id == issueId }) else { return (0, 0, false) }
        let now = Date()
        // RULEBOOK §13 catalog `hs_toolbox_reminder`: never the signed-in sender; each row stamped with `actorUserId`.
        let senderUid = Auth.auth().currentUser?.uid
        let sender: Any
        if let me = userStore.currentUser {
            sender = RulebookPeople.person(me)
        } else {
            sender = senderUid ?? ""
        }
        let title = CanonicalBusinessEngine.toolboxReminderTalkTitle(
            talkId: issue.talkId,
            ramsDocumentId: issue.ramsDocumentId,
            talks: libraryTalks.filter { $0.id == issue.talkId }.map { (id: $0.id, title: $0.title) },
            ramsDocuments: data.ramsDocuments.map { (id: $0.id, title: $0.title) }
        )
        guard let title, let reminder = CanonicalBusinessEngine.toolboxTalkReminder(
            issueId: issue.id,
            publishAt: issue.publishAt,
            signatures: data.signatures
                .filter { $0.issueId == issueId }
                .map { (id: $0.id, issueId: $0.issueId, userId: $0.userId, status: $0.status.rawValue) },
            talkTitle: title,
            sender: sender,
            roster: RulebookPeople.roster(userStore.organizationUsers),
            jobId: project.documentId,
            isSmallWorks: project.isSmallWorksDocument,
            now: now
        ) else {
            errorMessage = CanonicalWriteUnavailableError(function: "toolboxTalkReminder").localizedDescription
            return (0, 0, false)
        }
        let pending = reminder.pendingUserIds
        guard !pending.isEmpty else { return (0, 0, false) }
        guard let orgId = organizationId(firebaseBackend: firebaseBackend, userStore: userStore) else {
            errorMessage = "Cannot save without organization."
            return (pending.count, 0, false)
        }
        do {
            try await firebaseBackend.saveToolboxReminder(reminder, project: project, organizationId: orgId)
        } catch {
            errorMessage = "The reminder was not sent. \(error.localizedDescription) Try again."
            return (pending.count, 0, false)
        }
        for idx in data.signatures.indices where data.signatures[idx].issueId == issueId
            && data.signatures[idx].status == .pending && pending.contains(data.signatures[idx].userId) {
            data.signatures[idx].reminderSentAt = now
        }
        for notice in reminder.notices {
            let notification = AppNotification(
                organizationId: orgId,
                type: .hsToolboxReminder,
                title: notice.title,
                message: notice.message,
                userId: notice.userId,
                // RULEBOOK 1.79.0 `notificationRelatedId`: `hs_toolbox_reminder` names the job the talk is on (its stored
                // id) with the job's collection, so the reminder opens that job's Health & safety.
                relatedKey: notice.relatedId ?? project.documentId,
                isRead: false,
                createdAt: now,
                requiresPermission: nil,
                catalogue: project.isSmallWorksDocument ? "smallWorks" : "projects"
            )
            try? await firebaseBackend.saveNotification(notification, organizationId: orgId, actorUserId: senderUid)
        }
        return (pending.count, reminder.notices.count, true)
    }

    /// Returns whether the removal was saved.
    @discardableResult
    func removeIssue(issueId: String, firebaseBackend: FirebaseBackend, userStore: UserStore) async -> Bool {
        data.issues.removeAll { $0.id == issueId }
        data.signatures.removeAll { $0.issueId == issueId }
        recalculateIssueStatuses()
        // RULEBOOK 1.9.0: a deliberate removal (the last issue can be removed) and its signatures go with it.
        return await saveChange(.removeIssue(issueId: issueId), firebaseBackend: firebaseBackend, userStore: userStore)
    }

    func isIssueScheduled(_ issue: HSToolboxIssue, now: Date = Date()) -> Bool {
        guard let publishAt = issue.publishAt else { return false }
        return publishAt > now
    }

    func scheduledIssues(now: Date = Date()) -> [HSToolboxIssue] {
        data.issues
            .filter { isIssueScheduled($0, now: now) }
            .sorted { ($0.publishAt ?? .distantFuture) < ($1.publishAt ?? .distantFuture) }
    }

    func visibleIssues(now: Date = Date()) -> [HSToolboxIssue] {
        data.issues
            .filter { !isIssueScheduled($0, now: now) }
    }

    /// Sending a talk to more people that got no answer, by issue: it may be stored, so the next try says so
    /// (`earlierTry`) and whoever it put on the talk is told.
    private var unansweredAdds: [String: ToolboxAddTry] = [:]

    /// Whether the new recipients were saved and who is to be told; nil when nothing was written (no issue, nobody new).
    @discardableResult
    func addRecipients(
        issueId: String,
        recipientIds: [String],
        firebaseBackend: FirebaseBackend,
        userStore: UserStore
    ) async -> (saved: Bool, noticeUserIds: [String])? {
        guard let issueIdx = data.issues.firstIndex(where: { $0.id == issueId }) else { return nil }
        var issue = data.issues[issueIdx]
        var allRecipients = Set(issue.recipientUserIds)
        var didAdd = false
        for userId in recipientIds where !userId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if allRecipients.insert(userId).inserted {
                let alreadyHasSignature = data.signatures.contains { $0.issueId == issueId && $0.userId == userId }
                if !alreadyHasSignature {
                    data.signatures.insert(
                        HSToolboxSignature(
                            id: UUID().uuidString,
                            issueId: issueId,
                            userId: userId,
                            status: .pending,
                            readConfirmed: false,
                            signatureImageBase64: nil,
                            signedAt: nil,
                            reminderSentAt: nil
                        ),
                        at: 0
                    )
                }
                didAdd = true
            }
        }
        let earlierTry = unansweredAdds[issueId]
        guard didAdd || earlierTry != nil else { return nil }
        issue.recipientUserIds = Array(allRecipients)
        data.issues[issueIdx] = issue
        recalculateIssueStatuses()
        let pressedAt = Date()
        let change = RulebookToolboxChange.addRecipients(
            issueId: issueId,
            addedUserIds: recipientIds,
            sender: userStore.currentUser.map { RulebookPeople.person($0) } ?? [:],
            job: toolboxJob(userStore: userStore),
            now: pressedAt,
            earlierTry: earlierTry
        )
        return await saveToolboxChange(change, issueId: issueId, firebaseBackend: firebaseBackend, userStore: userStore) { failure in
            self.unansweredAdds[issueId] = failure.flatMap {
                ToolboxAddTry.kept(earlierTry, at: pressedAt, userIds: recipientIds, after: $0)
            }
        }
    }

    private func toolboxJob(userStore: UserStore) -> [String: Any] {
        RulebookToolboxChange.job(
            id: project.documentId,
            isSmallWorks: project.isSmallWorksDocument,
            siteName: project.siteName,
            roster: RulebookPeople.roster(userStore.organizationUsers)
        )
    }

    /// Saves an issued talk, or the people added to one, from the job's stored document (`saveToolboxTalkChange`), then
    /// shows that talk as it was stored. The change is already on screen: when it is not saved the stored copy is read
    /// back and the reason shown, as in `saveChange`. Nil: nobody was new and nobody is still to be told. `onEnd` is told
    /// when the save has ended: nil when it was answered, else why it failed. `ramsDocumentId`: a RAMS sent for signatures,
    /// whose request may have been stored under another id by another phone.
    private func saveToolboxChange(
        _ change: RulebookToolboxChange,
        issueId: String,
        ramsDocumentId: String? = nil,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore,
        onEnd: (Error?) -> Void = { _ in }
    ) async -> (saved: Bool, noticeUserIds: [String])? {
        guard let orgId = organizationId(firebaseBackend: firebaseBackend, userStore: userStore) else {
            errorMessage = "Cannot save without organization."
            return (saved: false, noticeUserIds: [])
        }
        do {
            let result = try await firebaseBackend.saveToolboxTalkChange(change, project: project, organizationId: orgId)
            onEnd(nil)
            if let refusal = result.refusal {
                await load(firebaseBackend: firebaseBackend, userStore: userStore)
                errorMessage = refusal
                return (saved: false, noticeUserIds: [])
            }
            if let stored = result.data {
                let request = ramsDocumentId.flatMap { Self.ramsRequest(for: $0, in: stored.issues) }
                showStored(issueId: request?.id ?? issueId, from: stored)
            }
            // Nothing to write, but an earlier try put them on the talk and nobody has told them yet.
            return result.saved || !result.noticeUserIds.isEmpty ? (saved: true, noticeUserIds: result.noticeUserIds) : nil
        } catch {
            onEnd(error)
            let reason = error.localizedDescription
            await load(firebaseBackend: firebaseBackend, userStore: userStore)
            errorMessage = "Your change was not saved. \(reason) Try again."
            return (saved: false, noticeUserIds: [])
        }
    }

    /// One issue, its signatures and its talk as stored. A signature made on this phone and still to be sent stays signed.
    private func showStored(issueId: String, from stored: HSProjectSafetyData) {
        guard let issue = stored.issues.first(where: { $0.id == issueId }) else { return }
        if let index = data.issues.firstIndex(where: { $0.id == issueId }) {
            data.issues[index] = issue
        } else {
            data.issues.insert(issue, at: 0)
        }
        let signedHere = Set(data.signatures.filter { $0.issueId == issueId && $0.status == .signed }.map { $0.userId })
        data.signatures.removeAll { $0.issueId == issueId && !signedHere.contains($0.userId) }
        data.signatures.insert(
            contentsOf: stored.signatures.filter { $0.issueId == issueId && !signedHere.contains($0.userId) },
            at: 0
        )
        if let talk = stored.talks.first(where: { $0.id == issue.talkId }), !data.talks.contains(where: { $0.id == talk.id }) {
            data.talks.append(talk)
        }
        recalculateIssueStatuses()
    }

    /// Returns whether the removal was saved; nil when nothing was written (no issue).
    @discardableResult
    func removeRecipient(
        issueId: String,
        recipientId: String,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore
    ) async -> Bool? {
        guard let issueIdx = data.issues.firstIndex(where: { $0.id == issueId }) else { return nil }
        data.issues[issueIdx].recipientUserIds.removeAll { $0 == recipientId }
        data.signatures.removeAll { $0.issueId == issueId && $0.userId == recipientId }
        recalculateIssueStatuses()
        // RULEBOOK 1.9.0: the removed recipient's signature for this issue is removed too.
        return await saveChange(
            .removeRecipient(issueId: issueId, userId: recipientId),
            firebaseBackend: firebaseBackend,
            userStore: userStore
        )
    }

    /// Saves the RAMS only: nobody is asked to sign it (RULEBOOK 1.184.0 §39, P710). Returns whether the upload and the
    /// save went through.
    @discardableResult
    func addRams(
        title: String,
        trade: String,
        reviewDate: Date?,
        attachedDocTitles: [String],
        localFileURL: URL?,
        originalFileName: String?,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore
    ) async -> Bool {
        var uploadedURL: String?
        let persisted = localFileURL.flatMap { HSImportedFile.persist($0) }
        let fileURL = persisted?.url ?? localFileURL
        let fileName = persisted?.name ?? originalFileName ?? localFileURL?.lastPathComponent
        if let fileURL,
           let orgId = organizationId(firebaseBackend: firebaseBackend, userStore: userStore) {
            do {
                uploadedURL = try await firebaseBackend.uploadHealthSafetyFile(
                    fileURL,
                    organizationId: orgId,
                    projectId: project.id,
                    category: "rams",
                    fileName: fileName ?? fileURL.lastPathComponent
                )
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
        }
        if localFileURL != nil && uploadedURL == nil {
            errorMessage = "Couldn’t upload the RAMS file. Check your connection and try again."
            return false
        }
        let upload = HealthSafetyUpload.rams(
            id: UUID().uuidString,
            title: title,
            trade: trade,
            reviewDate: reviewDate,
            attachedDocTitles: attachedDocTitles,
            fileURL: uploadedURL,
            fileName: originalFileName,
            now: Date()
        )
        return await saveUpload(upload, firebaseBackend: firebaseBackend, userStore: userStore)
    }

    /// The press of "Send for signatures" (RULEBOOK 1.184.0 §39 `ramsSignatureWrite`): a RAMS has one request, so a later
    /// press adds whoever it does not hold yet. `issueId`: made when the sheet opened. Nobody gets a notice, as before.
    /// Returns whether it was saved; nil when nobody was new.
    @discardableResult
    func issueRams(
        document: HSRamsDocument,
        issueId: String,
        recipients: [String],
        issuedByUserId: String,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore
    ) async -> Bool? {
        let change = RulebookToolboxChange.ramsSignatures(
            issueId: issueId,
            ramsDocumentId: document.id,
            recipientUserIds: recipients,
            sender: userStore.currentUser.map { RulebookPeople.person($0) } ?? ["id": issuedByUserId],
            job: toolboxJob(userStore: userStore),
            now: Date()
        )
        return await saveToolboxChange(
            change,
            issueId: issueId,
            ramsDocumentId: document.id,
            firebaseBackend: firebaseBackend,
            userStore: userStore
        )?.saved
    }

    /// The request a RAMS has already (`ramsSignatureRequest`).
    func ramsRequest(for ramsDocumentId: String) -> HSToolboxIssue? {
        Self.ramsRequest(for: ramsDocumentId, in: data.issues)
    }

    private static func ramsRequest(for ramsDocumentId: String, in issues: [HSToolboxIssue]) -> HSToolboxIssue? {
        let id = CanonicalBusinessEngine.ramsSignatureRequestId(
            issues.map { (id: $0.id, ramsDocumentId: $0.ramsDocumentId) }, ramsDocumentId: ramsDocumentId
        )
        return id.flatMap { id in issues.first { $0.id == id } }
    }

    /// Returns whether the upload and the save went through.
    @discardableResult
    func addOtherDoc(
        title: String,
        trade: String?,
        category: String,
        issuableToClient: Bool,
        localFileURL: URL?,
        originalFileName: String?,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore
    ) async -> Bool {
        var uploadedURL: String?
        let persisted = localFileURL.flatMap { HSImportedFile.persist($0) }
        let fileURL = persisted?.url ?? localFileURL
        let fileName = persisted?.name ?? originalFileName ?? localFileURL?.lastPathComponent
        if let fileURL,
           let orgId = organizationId(firebaseBackend: firebaseBackend, userStore: userStore) {
            do {
                uploadedURL = try await firebaseBackend.uploadHealthSafetyFile(
                    fileURL,
                    organizationId: orgId,
                    projectId: project.id,
                    category: StorageUploadPolicy.healthSafetyOtherFolder,
                    fileName: fileName ?? fileURL.lastPathComponent
                )
            } catch {
                errorMessage = error.localizedDescription
                return false
            }
        }
        if localFileURL != nil && uploadedURL == nil {
            errorMessage = "Couldn’t upload the H&S document. Check your connection and try again."
            return false
        }
        let upload = HealthSafetyUpload.otherDocument(
            id: UUID().uuidString,
            title: title,
            trade: trade,
            siteWide: category == "site_wide",
            issuableToClient: issuableToClient,
            fileURL: uploadedURL,
            fileName: originalFileName,
            now: Date()
        )
        return await saveUpload(upload, firebaseBackend: firebaseBackend, userStore: userStore)
    }

    func signatures(for issueId: String) -> [HSToolboxSignature] {
        data.signatures.filter { $0.issueId == issueId }
    }

    func trackingSignOffTotals(now: Date = Date()) -> (signed: Int, total: Int) {
        let allSigs = visibleIssues(now: now).flatMap { signatures(for: $0.id) }
        let signed = allSigs.filter { $0.status == .signed }.count
        return (signed, allSigs.count)
    }

    func issueDisplayTitle(_ issue: HSToolboxIssue) -> String {
        if let ramsId = issue.ramsDocumentId,
           let rams = data.ramsDocuments.first(where: { $0.id == ramsId }) {
            return rams.title
        }
        return ToolboxTalkLibrary.resolvedTitle(talkId: issue.talkId, storedTalks: libraryTalks)
    }

    /// RULEBOOK 1.8.0: `healthSafetyIssueStatus` (complete when every recipient signed; scheduled stays scheduled).
    private func recalculateIssueStatuses() {
        let rows = data.signatures.map { (issueId: $0.issueId, userId: $0.userId, status: $0.status.rawValue) }
        data.issues = data.issues.map { issue in
            var updated = issue
            if let token = CanonicalBusinessEngine.healthSafetyIssueStatus(
                issueId: issue.id,
                status: issue.status == .completed ? "complete" : issue.status.rawValue,
                recipientUserIds: issue.recipientUserIds,
                signatures: rows
            ) {
                updated.status = HSToolboxIssueStatus.fromRulebook(token)
            }
            return updated
        }
    }

    /// Saves one change from the job's document as it is stored now (`saveHealthSafetyChange`). The change is already on
    /// screen: when it is not saved the stored copy is read back and the reason shown. Returns whether it was stored.
    @discardableResult
    private func saveChange(
        _ change: HealthSafetyListChange,
        firebaseBackend: FirebaseBackend,
        userStore: UserStore
    ) async -> Bool {
        guard let orgId = organizationId(firebaseBackend: firebaseBackend, userStore: userStore) else {
            errorMessage = "Cannot save without organization."
            return false
        }
        data.updatedAt = Date()
        do {
            try await firebaseBackend.saveHealthSafetyChange(change, project: project, organizationId: orgId)
        } catch {
            // This one only ever follows a signature that is stored: "not saved" would send the person back to sign again.
            // The next signature on the job works every status out again.
            if case .issueStatuses = change { return false }
            let reason = error.localizedDescription
            await load(firebaseBackend: firebaseBackend, userStore: userStore)
            errorMessage = "Your change was not saved. \(reason) Try again."
            return false
        }
        return true
    }

    private func organizationId(firebaseBackend: FirebaseBackend, userStore: UserStore) -> String? {
        // AGENTS rule 2: the open organisation only, never the home company in `users/{uid}.organizationId`.
        let orgId = firebaseBackend.currentOrganization?.firestoreDocumentId
        guard let orgId else { return nil }
        let trimmed = orgId.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

}

struct ProjectHealthSafetyView: View {
    let project: Project
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var userStore: UserStore
    @EnvironmentObject var firebaseBackend: FirebaseBackend
    @EnvironmentObject var bookingStore: BookingStore
    @EnvironmentObject var operativeStore: OperativeStore
    @EnvironmentObject var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject var notificationService: NotificationService
    @EnvironmentObject var smartCache: SmartCacheService
    @StateObject private var vm: ProjectHealthSafetyViewModel

    /// Every id of the signed-in person, lower case (rulebook `personIdSet`: own id, former and same-email ids, and
    /// the sign-in uid). Signature rows are matched against these without case, so a talk signed on web, or under an
    /// older id, still shows as this person's signature.
    private var myIdKeys: Set<String> {
        guard let me = userStore.currentUser else { return [] }
        var ids = RulebookPeople.ownerIds(for: me, users: userStore.organizationUsers)
        if let uid = firebaseBackend.currentUser?.uid, !uid.isEmpty { ids.append(uid) }
        return Set(ids.map(ProjectHealthSafetyViewModel.idKey).filter { !$0.isEmpty })
    }


    @State private var managerTab: HSManagerTab = .hub
    @State private var operativeTab: HSOperativeTab = .toolbox
    @State private var selectedTradeFilter: String = "All"
    @State private var talkSearchText = ""
    @State private var ramsSearchText = ""
    @State private var otherSearchText = ""
    @State private var showingIssueSheet = false
    @State private var showingUploadTalkSheet = false
    @State private var selectedTalkForIssue: HSToolboxTalk?
    @State private var selectedTalkForPreview: HSToolboxTalk?
    @State private var selectedIssueToTrack: HSToolboxIssue?
    @State private var selectedIssueToSign: HSToolboxIssue?
    @State private var selectedIssueToView: HSToolboxIssue?
    @State private var showingAddRams = false
    @State private var showingAddOtherDoc = false
    @State private var operativeWeekFilter: Date?
    @State private var talkShareItem: HSShareItem?
    @State private var signedShareItem: HSShareItem?
    @State private var showingScheduledTalks = false
    @State private var selectedIssueToAddRecipients: HSToolboxIssue?
    @State private var reminderSuccessMessage: String?
    @State private var showAllAssignedInHub = false
    @State private var showAllAssignedInTracking = false
    @State private var documentPreview: HSDocumentPreviewItem?
    @State private var selectedRamsDocument: HSRamsDocument?
    @State private var selectedRamsToSend: HSRamsToSend?
    @State private var selectedOtherDocument: HSOtherDocument?
    @State private var selectedCustomSignedIssue: HSToolboxIssue?

    init(project: Project) {
        self.project = project
        _vm = StateObject(wrappedValue: ProjectHealthSafetyViewModel(project: project))
    }

    private var isOperative: Bool {
        userStore.isOperativeMode()
    }

    private var tradeFilters: [String] {
        var trades = Set<String>(["All", "General", "My uploads"])
        for talk in vm.libraryTalks where !talk.isGeneral {
            for trade in talk.trades where !trade.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                trades.insert(trade)
            }
        }
        return ["All", "General"] + trades.filter { $0 != "All" && $0 != "General" && $0 != "My uploads" }.sorted() + ["My uploads"]
    }

    private var filteredLibraryTalks: [HSToolboxTalk] {
        let talks = vm.libraryTalks.filter { talk in
            let matchesSearch: Bool = talkSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || talk.displayTitle.localizedCaseInsensitiveContains(talkSearchText)
                || talk.purpose.localizedCaseInsensitiveContains(talkSearchText)
                || talk.id.localizedCaseInsensitiveContains(talkSearchText)
            guard matchesSearch else { return false }
            switch selectedTradeFilter {
            case "All":
                return true
            case "General":
                return talk.isGeneral
            case "My uploads":
                return talk.source == .uploaded
            default:
                return talk.trades.contains(where: { $0.caseInsensitiveCompare(selectedTradeFilter) == .orderedSame })
            }
        }
        // By trade, A to Z inside each, as the website lists them (owner, 24 Dec); "My uploads" newest first.
        return selectedTradeFilter == "My uploads"
            ? ToolboxTalkLibrary.uploadsFirst(talks)
            : vm.libraryOrder.sorted(talks, id: { $0.id })
    }

    private var filteredRamsDocuments: [HSRamsDocument] {
        let search = ramsSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !search.isEmpty else { return vm.data.ramsDocuments }
        return vm.data.ramsDocuments.filter { doc in
            doc.title.localizedCaseInsensitiveContains(search)
                || doc.trade.localizedCaseInsensitiveContains(search)
                || doc.shownStatus.text.localizedCaseInsensitiveContains(search)
                || (doc.fileName ?? "").localizedCaseInsensitiveContains(search)
        }
    }

    private var filteredOtherDocuments: [HSOtherDocument] {
        let search = otherSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !search.isEmpty else { return vm.data.otherDocuments }
        return vm.data.otherDocuments.filter { doc in
            doc.title.localizedCaseInsensitiveContains(search)
                || (doc.trade ?? "").localizedCaseInsensitiveContains(search)
                || doc.category.localizedCaseInsensitiveContains(search)
                || (doc.fileName ?? "").localizedCaseInsensitiveContains(search)
        }
    }

    private func hsUploadedOnLabel(_ date: Date) -> String {
        "Uploaded \(date.organisationText())"
    }

    private var groupedLibraryTalks: [(title: String, talks: [HSToolboxTalk])] {
        if selectedTradeFilter != "All" {
            return [(selectedTradeFilter, filteredLibraryTalks)]
        }
        var grouped: [String: [HSToolboxTalk]] = [:]
        for talk in filteredLibraryTalks {
            if talk.source == .uploaded {
                grouped["My uploads", default: []].append(talk)
                continue
            }
            if talk.isGeneral {
                grouped["General", default: []].append(talk)
            } else if !talk.trades.isEmpty {
                for trade in talk.trades {
                    let key = trade.trimmingCharacters(in: .whitespacesAndNewlines)
                    grouped[key, default: []].append(talk)
                }
            } else {
                grouped["Other", default: []].append(talk)
            }
        }
        let trades = vm.libraryOrder.trades
        let place = { (name: String) -> Int in
            trades.firstIndex { $0.caseInsensitiveCompare(ToolboxTalkLibrary.websiteTrade(name)) == .orderedSame } ?? trades.count
        }
        let names = grouped.keys.filter { $0 != "My uploads" }.sorted { first, second in
            let a = place(first)
            let b = place(second)
            return a == b ? first < second : a < b
        }
        var sections: [(title: String, talks: [HSToolboxTalk])] = names.map { (title: $0, talks: grouped[$0] ?? []) }
        if let uploads = grouped["My uploads"] { sections.append((title: "My uploads", talks: ToolboxTalkLibrary.uploadsFirst(uploads))) }
        return sections
    }

    private var availableOperativeWeeks: [Date] {
        let mine = myIdKeys
        let calendar = OrganizationRulebookContext.calendar
        let weeks = Set(vm.visibleIssues().compactMap { issue -> Date? in
            guard vm.signatures(for: issue.id).contains(where: { mine.contains(ProjectHealthSafetyViewModel.idKey($0.userId)) }) else { return nil }
            return calendar.dateInterval(of: .weekOfYear, for: issue.weekCommencing)?.start
        })
        return weeks.sorted(by: >)
    }

    private var liveRecipientUserIds: Set<String> {
        var ids = Set<String>()
        for booking in managerScheduleStore.managerSiteBookings
        where (booking.locationType == .project || booking.locationType == .smallWork) && booking.locationId == project.id {
            ids.insert(booking.userId)
        }
        let operativeById = Dictionary(operativeStore.operatives.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let userByEmail = Dictionary(
            userStore.organizationUsers.map { ($0.email.lowercased(), $0) },
            uniquingKeysWith: { _, last in last }
        )
        let people = LabourBookingPeople(operatives: operativeStore.operatives, users: userStore.organizationUsers)
        for booking in bookingStore.bookings where booking.projectId == project.id && booking.occupiesDay {
            let person = people.person(for: booking.operativeId)
            if let operative = person.operative ?? operativeById[booking.operativeId],
               let user = userByEmail[operative.email.lowercased()] {
                ids.insert(user.id)
            } else if let user = person.user {
                ids.insert(user.id)
            }
        }
        return ids
    }

    /// Who is booked on this job, for the people a RAMS can be sent to (`ramsRecipientChoices`).
    private var ramsJob: RulebookJSONBox {
        ToolboxRecipients.ramsJob(
            id: project.id,
            bookings: bookingStore.bookings,
            managerSiteBookings: managerScheduleStore.managerSiteBookings,
            operatives: operativeStore.operatives,
            managers: operativeStore.allManagers
        )
    }

    private var contextKind: String {
        project.isSmallWorksDocument ? "Small Work" : "Project"
    }

    /// Everyone's unsigned rows, a scheduled talk's included as before (Q8, 23 Dec, is open). Somebody who signed under
    /// another of their ids is not waited for (RULEBOOK §1, 1.157.0).
    private var pendingSignatureCount: Int {
        ToolboxRecipients.stillToSign(vm.data.signatures, users: userStore.organizationUsers)
    }

    /// What the signed-in person is asked to sign here (RULEBOOK 1.152.0 §39): one talk sent to two of their ids is one,
    /// and signed once it is signed under either.
    private func talksToSign(_ mine: Set<String>) -> (count: Int, signatureIds: [String: String])? {
        CanonicalBusinessEngine.toolboxTalksToSign(
            issues: vm.data.issues.map { (id: $0.id, publishAt: $0.publishAt, issuedAt: $0.issuedAt) },
            signatures: vm.data.signatures.map { (id: $0.id, issueId: $0.issueId, userId: $0.userId, status: $0.status.rawValue) },
            personIds: Array(mine),
            now: Date(),
            timeZone: OrganizationRulebookContext.timeZoneIdentifier
        )
    }

    /// How many talks the signed-in person still has to sign. Their unsigned rows when the script does not answer, so a
    /// talk to sign is never kept from them.
    private var talksToSignCount: Int {
        let mine = myIdKeys
        if let answer = talksToSign(mine) { return answer.count }
        return vm.data.signatures.filter {
            mine.contains(ProjectHealthSafetyViewModel.idKey($0.userId)) && $0.status == .pending
        }.count
    }

    /// The signed-in person's signature row on a talk: the one `talksToSign` names, else their first.
    private func mySignature(on issueId: String, mine: Set<String>, signatureIds: [String: String]) -> HSToolboxSignature? {
        let rows = vm.signatures(for: issueId).filter { mine.contains(ProjectHealthSafetyViewModel.idKey($0.userId)) }
        return rows.first(where: { $0.id == signatureIds[issueId] }) ?? rows.first
    }

    /// Navy header context (same site name, job number and kind the old blue hero card showed).
    private var hsNavyContextTitle: some View {
        HStack(alignment: .top, spacing: 12) {
            PPNavyPageTitle(
                eyebrow: "\(project.jobNumber) · \(contextKind)",
                title: project.siteName
            )
            Spacer(minLength: 8)
            PPIconTile(symbol: "shield.lefthalf.filled", family: .sites, size: 40)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HSNavBar(
                    title: "Health & Safety",
                    subtitle: "\(project.jobNumber) · \(project.siteName)",
                    onBack: { dismiss() }
                )

                hsNavyContextTitle
                    .padding(.horizontal, PPMetrics.screenGutter)
                    .padding(.top, 4)
                    .padding(.bottom, 16)

                if isOperative {
                    HSSegmented(items: operativeSegments, selection: $operativeTab)
                        .padding(.bottom, 6)
                } else {
                    HSSegmented(items: managerSegments, selection: $managerTab)
                        .padding(.bottom, 6)
                }
            }
            .padding(.bottom, PPMetrics.headerBottomPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .ppNavyHeader()

            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if isOperative {
                        operativeContent
                    } else {
                        managerContent
                    }
                }
                .hsGutter()
                .padding(.top, 4)
                .padding(.bottom, 28)
            }
            .modifier(HSSafetyContentSheet())
        }
        .background(PPColor.page.ignoresSafeArea())
        .toolbar(.hidden, for: .navigationBar)
        .overlay {
            if vm.isLoading {
                ProgressView("Loading H&S...")
                    .padding(14)
                    .background(.ultraThinMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .task(id: firebaseBackend.currentOrganization?.firestoreDocumentId ?? "") {
            guard !(firebaseBackend.currentOrganization?.firestoreDocumentId ?? "").isEmpty else { return }
            vm.lastKnownOnline = smartCache.isOnline
            await vm.loadIfNeeded(firebaseBackend: firebaseBackend, userStore: userStore)
            if operativeWeekFilter == nil {
                operativeWeekFilter = availableOperativeWeeks.first
            }
        }
        .listensWhileOpen("healthSafety", key: "healthSafety", targetSuffix: project.documentId,
                          firebaseBackend: firebaseBackend,
                          query: { org in
                              let ids = CanonicalBusinessEngine.healthSafetyDocumentIds(
                                  jobId: project.documentId,
                                  isSmallWorks: project.isSmallWorksDocument
                              ) ?? []
                              return org.collection("settings").whereField(FieldPath.documentID(), in: ids.isEmpty ? ["-"] : ids)
                          }) {
            vm.lastKnownOnline = smartCache.isOnline
            await vm.load(firebaseBackend: firebaseBackend, userStore: userStore)
        }
        .onChange(of: smartCache.isOnline) { _, online in
            vm.lastKnownOnline = online
            // Back online with signatures made offline: read again so each is confirmed (or reported) from the server.
            guard online, !vm.pendingSyncSignatureKeys.isEmpty else { return }
            Task { await vm.load(firebaseBackend: firebaseBackend, userStore: userStore) }
        }
        .alert("Health & Safety", isPresented: Binding<Bool>(
            get: { vm.errorMessage != nil || reminderSuccessMessage != nil },
            set: { _ in
                vm.errorMessage = nil
                reminderSuccessMessage = nil
            }
        )) {
            Button("OK", role: .cancel) {}
                .accessibilityIdentifier("projectHealthSafety.ok")
        } message: {
            Text(vm.errorMessage ?? reminderSuccessMessage ?? "")
        }
        .sheet(isPresented: $showingIssueSheet) {
            HSIssueTalkSheet(
                talks: vm.libraryTalks,
                order: vm.libraryOrder,
                preselectedTalkId: selectedTalkForIssue?.id,
                liveRecipientUserIds: liveRecipientUserIds
            ) { selectedTalk, weekCommencing, recipients in
                Task {
                    let issued = await vm.issueTalk(
                        talk: selectedTalk,
                        weekCommencing: weekCommencing,
                        recipients: recipients,
                        issuedByUserId: userStore.currentUser?.id ?? "unknown",
                        firebaseBackend: firebaseBackend,
                        userStore: userStore
                    )
                    if let issued { Feedback.saved(issued) }
                    guard vm.errorMessage == nil else { return }
                    // RULEBOOK 1.134.0 §13 (row 14): `noticePersonName`.
                    let rawIssuer = userStore.currentUser?.noticeName ?? ""
                    await notificationService.notifyToolboxTalkIssued(
                        projectId: project.id,
                        siteName: project.siteName,
                        talkTitle: selectedTalk.displayTitle,
                        issuedByName: rawIssuer.isEmpty ? CanonicalBusinessEngine.noticePersonUnknownName : rawIssuer,
                        issuedByUserId: userStore.currentUser?.id,
                        recipientUserIds: recipients,
                        issueId: vm.lastIssuedIssueId,
                        jobDocumentId: project.documentId,
                        isSmallWorks: project.isSmallWorksDocument
                    )
                }
            }
            .environmentObject(userStore)
        }
        .sheet(item: $selectedIssueToTrack) { issue in
            HSTrackIssueView(
                issue: issue,
                talk: vm.libraryTalks.first(where: { $0.id == issue.talkId }),
                displayTitle: vm.issueDisplayTitle(issue),
                signatures: vm.signatures(for: issue.id)
            ) {
                Task {
                    let reminder = await vm.sendReminder(issueId: issue.id, firebaseBackend: firebaseBackend, userStore: userStore)
                    let reminded = reminder.reminded
                    await MainActor.run {
                        if let message = ToolboxTalkSigning.reminderMessage(
                            reminded: reminded, told: reminder.told, saved: reminder.saved
                        ) {
                            reminderSuccessMessage = message
                        }
                        if reminded > 0 { Feedback.saved(reminder.saved) }
                    }
                }
            } onViewSignedTalk: {
                let issueCopy = issue
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    openSignedTalkFromTracking(issueCopy)
                }
            } onRemoveIssue: {
                Task {
                    let removed = await vm.removeIssue(issueId: issue.id, firebaseBackend: firebaseBackend, userStore: userStore)
                    Feedback.saved(removed)
                }
                selectedIssueToTrack = nil
            } onSendToFurtherOperatives: {
                selectedIssueToAddRecipients = issue
            }
            .environmentObject(userStore)
        }
        .sheet(item: $selectedIssueToAddRecipients) { issue in
            HSAddRecipientsSheet(
                heading: "Send to further operatives",
                intro: "Select additional recipients for this toolbox talk. Existing recipients are excluded.",
                currentRecipientUserIds: Set(issue.recipientUserIds),
                liveRecipientUserIds: liveRecipientUserIds,
                ramsJob: issue.ramsDocumentId == nil ? nil : ramsJob
            ) { selectedUserIds in
                Task {
                    guard let added = await vm.addRecipients(
                        issueId: issue.id,
                        recipientIds: selectedUserIds,
                        firebaseBackend: firebaseBackend,
                        userStore: userStore
                    ) else { return }
                    Feedback.saved(added.saved)
                    if added.saved { await notifyToolboxTalkRecipientsAdded(issue: issue, added: added.noticeUserIds) }
                }
            }
            .environmentObject(userStore)
        }
        .sheet(item: $selectedIssueToSign) { issue in
            HSSignTalkView(
                issue: issue,
                talk: vm.libraryTalks.first(where: { $0.id == issue.talkId }),
                rams: vm.data.ramsDocuments.first(where: { $0.id == issue.ramsDocumentId }),
                offlineBlockedMessage: (smartCache.isOnline || OfflinePolicy.isEnabled(.signToolboxTalk, isOnline: false))
                    ? nil : ProjectHealthSafetyViewModel.offlineSignRefusedMessage
            ) { base64Signature in
                Task {
                    let signed = await vm.signTalk(
                        issueId: issue.id,
                        userId: userStore.currentUser?.id ?? "",
                        myIdKeys: myIdKeys,
                        readConfirmed: true,
                        signatureImageBase64: base64Signature,
                        isOnline: smartCache.isOnline,
                        firebaseBackend: firebaseBackend,
                        userStore: userStore
                    )
                    // Signed offline: kept on this phone and synced later (`savedOffline`), read from the view
                    // model's own Pending sync list.
                    let queued = vm.signatures(for: issue.id).contains { vm.isPendingSync($0) }
                    Feedback.saved(signed, pendingSync: queued)
                }
            }
        }
        .sheet(item: $selectedIssueToView) { issue in
            let mine = myIdKeys
            let signature = mySignature(on: issue.id, mine: mine, signatureIds: talksToSign(mine)?.signatureIds ?? [:])
            HSSignedTalkView(
                issue: issue,
                talk: vm.libraryTalks.first(where: { $0.id == issue.talkId }),
                rams: vm.data.ramsDocuments.first(where: { $0.id == issue.ramsDocumentId }),
                signature: signature,
                isPendingSync: signature.map(vm.isPendingSync) ?? false
            )
        }
        .sheet(item: $selectedTalkForPreview) { talk in
            HSToolboxTalkDetailView(talk: talk) {
                selectedTalkForIssue = talk
                selectedTalkForPreview = nil
                showingIssueSheet = true
            } onDownload: {
                downloadTalkFromLibrary(talk)
            }
        }
        .sheet(item: $talkShareItem) { item in
            HSDocumentShareSheet(activityItems: [item.url])
        }
        .sheet(item: $signedShareItem) { item in
            HSDocumentShareSheet(activityItems: [item.url])
        }
        .sheet(item: $documentPreview) { item in
            InAppRemoteDocumentViewer(source: item.source, title: item.title, noun: item.noun)
        }
        .sheet(item: $selectedRamsDocument) { doc in
            HSRamsDocumentDetailView(document: doc) {
                selectedRamsDocument = nil
                selectedRamsToSend = HSRamsToSend(document: doc)
            }
        }
        .sheet(item: $selectedRamsToSend) { rams in
            HSAddRecipientsSheet(
                heading: "Send RAMS for signatures",
                intro: "Choose everyone who must sign this RAMS. Tracking uses signed signatures out of everyone it was sent to.",
                currentRecipientUserIds: Set(vm.ramsRequest(for: rams.document.id)?.recipientUserIds ?? []),
                liveRecipientUserIds: [],
                ramsJob: ramsJob
            ) { selectedUserIds in
                Task {
                    let issued = await vm.issueRams(
                        document: rams.document,
                        issueId: rams.issueId,
                        recipients: selectedUserIds,
                        issuedByUserId: userStore.currentUser?.id ?? "unknown",
                        firebaseBackend: firebaseBackend,
                        userStore: userStore
                    )
                    if let issued { Feedback.saved(issued) }
                }
            }
            .environmentObject(userStore)
        }
        .sheet(item: $selectedOtherDocument) { doc in
            HSOtherDocumentDetailView(document: doc)
        }
        .sheet(item: $selectedCustomSignedIssue) { issue in
            if let talk = vm.libraryTalks.first(where: { $0.id == issue.talkId }) {
                HSCustomSignedTalkView(
                    talk: talk,
                    issue: issue,
                    signatures: vm.signatures(for: issue.id),
                    users: userStore.organizationUsers
                )
            }
        }
        .sheet(isPresented: $showingScheduledTalks) {
            HSScheduledTalksView(
                issues: vm.scheduledIssues(),
                talksById: Dictionary(vm.libraryTalks.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last }),
                usersById: Dictionary(userStore.organizationUsers.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last }),
                onCancelIssue: { issue in
                    Task {
                        let removed = await vm.removeIssue(issueId: issue.id, firebaseBackend: firebaseBackend, userStore: userStore)
                        Feedback.saved(removed)
                    }
                },
                onAddRecipients: { issue, newRecipientIds in
                    Task {
                        guard let added = await vm.addRecipients(
                            issueId: issue.id,
                            recipientIds: newRecipientIds,
                            firebaseBackend: firebaseBackend,
                            userStore: userStore
                        ) else { return }
                        Feedback.saved(added.saved)
                        if added.saved { await notifyToolboxTalkRecipientsAdded(issue: issue, added: added.noticeUserIds) }
                    }
                },
                onRemoveRecipient: { issue, recipientId in
                    Task {
                        let removed = await vm.removeRecipient(issueId: issue.id, recipientId: recipientId, firebaseBackend: firebaseBackend, userStore: userStore)
                        if let removed { Feedback.saved(removed) }
                    }
                },
                liveRecipientUserIds: liveRecipientUserIds
            )
            .environmentObject(userStore)
        }
        .sheet(isPresented: $showingUploadTalkSheet) {
            HSUploadTalkSheet { title, trade, purpose, keyPoints, localFileURL, originalFileName in
                Task {
                    let uploaded = await vm.addUploadedTalk(
                        title: title,
                        trade: trade,
                        purpose: purpose,
                        keyPoints: keyPoints,
                        localFileURL: localFileURL,
                        originalFileName: originalFileName,
                        firebaseBackend: firebaseBackend,
                        userStore: userStore
                    )
                    Feedback.saved(uploaded)
                }
            }
        }
        .sheet(isPresented: $showingAddRams) {
            HSRamsUploadSheet { title, trade, reviewDate, attachedDocTitles, localFileURL, originalFileName in
                Task {
                    let uploaded = await vm.addRams(
                        title: title,
                        trade: trade ?? "General",
                        reviewDate: reviewDate,
                        attachedDocTitles: attachedDocTitles,
                        localFileURL: localFileURL,
                        originalFileName: originalFileName,
                        firebaseBackend: firebaseBackend,
                        userStore: userStore
                    )
                    Feedback.saved(uploaded)
                }
            }
        }
        .sheet(isPresented: $showingAddOtherDoc) {
            HSOtherDocumentUploadSheet { title, trade, category, issuableToClient, localFileURL, originalFileName in
                Task {
                    let uploaded = await vm.addOtherDoc(
                        title: title,
                        trade: trade,
                        category: category ?? "trade",
                        issuableToClient: issuableToClient,
                        localFileURL: localFileURL,
                        originalFileName: originalFileName,
                        firebaseBackend: firebaseBackend,
                        userStore: userStore
                    )
                    Feedback.saved(uploaded)
                }
            }
        }
    }

    private var managerSegments: [HSSegmented<HSManagerTab>.Item] {
        [
            .init(id: .hub, title: "Hub", icon: "square.grid.2x2.fill"),
            .init(id: .library, title: "Library", icon: "books.vertical.fill"),
            .init(id: .tracking, title: "Tracking", icon: "checkmark.seal.fill", count: pendingSignatureCount),
            .init(id: .rams, title: "RAMS", icon: "doc.richtext.fill", count: vm.data.ramsDocuments.count),
            .init(id: .other, title: "Other", icon: "folder.fill", count: vm.data.otherDocuments.count)
        ]
    }

    private var operativeSegments: [HSSegmented<HSOperativeTab>.Item] {
        let pendingMine = talksToSignCount
        return [
            .init(id: .toolbox, title: "Toolbox", icon: "checkmark.seal.fill", count: pendingMine),
            .init(id: .rams, title: "RAMS", icon: "doc.richtext.fill", count: vm.data.ramsDocuments.count),
            .init(id: .other, title: "Other", icon: "folder.fill", count: vm.data.otherDocuments.count)
        ]
    }

    /// RULEBOOK 1.111.0 §13 (owner report 7 Dec): people added to an issued talk ("Send to further operatives", or a
    /// scheduled talk's recipients) get the same `toolbox_talk_issued` as at first issue — only the newly added people
    /// (`toolboxTalkAddedRecipients`), once each, never the person adding them.
    /// `added`: the people the save says are to be told (`toolboxTalkAddedRecipients` on the stored talk).
    private func notifyToolboxTalkRecipientsAdded(issue: HSToolboxIssue, added: [String]) async {
        // RULEBOOK 1.134.0 §13 (row 14): `noticePersonName`.
        let rawIssuer = userStore.currentUser?.noticeName ?? ""
        await notificationService.notifyToolboxTalkIssued(
            projectId: project.id,
            siteName: project.siteName,
            talkTitle: vm.issueDisplayTitle(issue),
            issuedByName: rawIssuer.isEmpty ? CanonicalBusinessEngine.noticePersonUnknownName : rawIssuer,
            issuedByUserId: userStore.currentUser?.id,
            recipientUserIds: added,
            issueId: issue.id,
            jobDocumentId: project.documentId,
            isSmallWorks: project.isSmallWorksDocument,
            alreadyIssuedUserIds: []
        )
    }

    private func openSignedTalkFromTracking(_ issue: HSToolboxIssue) {
        if let talk = vm.libraryTalks.first(where: { $0.id == issue.talkId }), talk.isCustomUpload {
            selectedCustomSignedIssue = issue
        } else {
            Task { await generateSignedIssuePDF(issue: issue) }
        }
    }

    private func downloadTalkFromLibrary(_ talk: HSToolboxTalk) {
        if talk.isCustomUpload, let remote = talk.storedFileURL {
            presentDocumentPreview(HSDocumentPreviewItem(title: talk.displayTitle, remoteURL: remote, noun: "toolbox talk"))
            return
        }
        guard let generated = HSTalkPDFBuilder.makePDF(for: talk) else { return }
        presentTalkShareSheet(with: generated)
    }

    private func downloadBlankTalkTemplate() {
        let blank = HSToolboxTalk(
            id: "TBT-BLANK",
            title: "Toolbox Talk — blank template",
            category: .general,
            isGeneral: true,
            trades: [],
            purpose: "Write the purpose of this talk here.",
            keyPoints: [
                "Key control point 1",
                "Key control point 2",
                "Key control point 3"
            ],
            source: .library,
            ownerOrganizationId: nil,
            status: .draft,
            version: 1,
            updatedAt: Date(),
            fileURL: nil
        )
        guard let generated = HSTalkPDFBuilder.makePDF(for: blank) else { return }
        presentTalkShareSheet(with: generated)
    }

    private func presentDocumentPreview(_ item: HSDocumentPreviewItem) {
        dismissActiveSheetsThen {
            documentPreview = item
        }
    }

    private func isIssueOverdue(_ issue: HSToolboxIssue) -> Bool {
        guard issue.status != .completed else { return false }
        // Guardrail 2 (rulebook 1.36.0 hand-off): the toolbox week is the organisation's, not the phone's.
        let calendar = OrganizationRulebookContext.calendar
        let weekStart = calendar.startOfDay(for: issue.weekCommencing)
        let weekEnd = calendar.date(byAdding: .day, value: 7, to: weekStart) ?? weekStart
        return weekEnd < Date()
    }

    private func myAssignedIssueEntries() -> [(issue: HSToolboxIssue, signature: HSToolboxSignature)] {
        let myUserId = userStore.currentUser?.id ?? ""
        guard !myUserId.isEmpty else { return [] }
        let mine = myIdKeys
        let signatureIds = talksToSign(mine)?.signatureIds ?? [:]
        return vm.visibleIssues().compactMap { issue in
            guard let signature = mySignature(on: issue.id, mine: mine, signatureIds: signatureIds) else { return nil }
            return (issue, signature)
        }
        .sorted { $0.issue.issuedAt > $1.issue.issuedAt }
    }

    private func generateSignedIssuePDF(issue: HSToolboxIssue) async {
        guard let talk = vm.libraryTalks.first(where: { $0.id == issue.talkId }) else { return }
        let signatures = vm.signatures(for: issue.id)
        let generated = await HSSignedTalkPDFBuilder.makePDF(
            talk: talk,
            issue: issue,
            signatures: signatures,
            userLookup: userStore.organizationUsers
        )
        await MainActor.run {
            guard let generated else { return }
            presentSignedShareSheet(with: generated)
        }
    }

    private func presentTalkShareSheet(with url: URL) {
        dismissActiveSheetsThen {
            talkShareItem = HSShareItem(url: url)
        }
    }

    private func presentSignedShareSheet(with url: URL) {
        dismissActiveSheetsThen {
            signedShareItem = HSShareItem(url: url)
        }
    }

    private func dismissActiveSheetsThen(_ action: @escaping () -> Void) {
        let hasPresentedSheet =
            selectedTalkForPreview != nil ||
            selectedIssueToTrack != nil ||
            selectedIssueToSign != nil ||
            selectedIssueToView != nil ||
            selectedRamsDocument != nil ||
            selectedOtherDocument != nil ||
            selectedCustomSignedIssue != nil ||
            documentPreview != nil

        if hasPresentedSheet {
            selectedTalkForPreview = nil
            selectedIssueToTrack = nil
            selectedIssueToSign = nil
            selectedIssueToView = nil
            selectedRamsDocument = nil
            selectedOtherDocument = nil
            selectedCustomSignedIssue = nil
            documentPreview = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                action()
            }
            return
        }
        action()
    }

    private var managerContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            switch managerTab {
            case .hub:
                managerHub
            case .library:
                managerLibrary
            case .tracking:
                managerTracking
            case .rams:
                managerRams
            case .other:
                managerOtherDocs
            }
        }
    }

    private var managerHub: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !isOperative {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Manager access")
                            .font(HSFont.cardTitle)
                            .foregroundStyle(.white)
                            .hsNoClip(1)
                        Text("Add, edit, issue & track all H&S records")
                            .font(HSFont.meta)
                            .foregroundStyle(.white.opacity(0.88))
                            .hsNoClip(2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(HS.heroBlue)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .shadow(color: HS.blue.opacity(0.28), radius: 16, y: 8)
                .padding(.top, 16)
            }

            let mine = myAssignedIssueEntries()
            HSSectionHeader(
                title: "My toolbox talks",
                trailing: mine.count > 3 ? "See all" : nil,
                trailingAction: {
                    showAllAssignedInHub = true
                    managerTab = .tracking
                }
            )

            if mine.isEmpty {
                HSEmptyState(
                    icon: "checkmark.seal",
                    title: "Nothing to sign",
                    message: "Toolbox talks issued to you will appear here for sign-off.",
                    actionTitle: isOperative ? nil : "Issue a talk",
                    action: isOperative ? nil : {
                        managerTab = .library
                        showingIssueSheet = true
                    }
                )
            } else {
                let visibleMine = showAllAssignedInHub ? mine : Array(mine.prefix(3))
                VStack(spacing: HSMetric.rowGap) {
                    ForEach(visibleMine, id: \.issue.id) { entry in
                        assignedTalkCard(entry)
                    }
                }
            }

            HSSectionHeader(title: "This \(contextKind.lowercased())")

            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: HSMetric.rowGap), GridItem(.flexible(), spacing: HSMetric.rowGap)],
                spacing: HSMetric.rowGap
            ) {
                HSStatTile(value: "\(vm.visibleIssues().count)", label: "Talks issued", accent: HS.ink, icon: "paperplane.fill") {
                    managerTab = .tracking
                }
                HSStatTile(value: "\(pendingSignatureCount)", label: "Awaiting signatures", accent: HS.amber, icon: "clock.fill") {
                    managerTab = .tracking
                }
                HSStatTile(value: "\(vm.data.ramsDocuments.count)", label: "RAMS documents", accent: HS.blue, icon: "doc.richtext.fill") {
                    managerTab = .rams
                }
                HSStatTile(value: "\(vm.scheduledIssues().count)", label: "Scheduled talks", accent: HS.violet, icon: "calendar") {
                    showingScheduledTalks = true
                }
            }

            HSSectionHeader(title: "Quick actions")

            VStack(spacing: HSMetric.rowGap) {
                HSActionRow(icon: "paperplane.fill", tint: HS.teal, title: "Issue a toolbox talk", subtitle: "Pick a talk and send it to operatives for sign-off") {
                    managerTab = .library
                    showingIssueSheet = true
                }
                HSActionRow(icon: "arrow.up.doc.fill", tint: HS.violet, title: "Upload a toolbox talk", subtitle: "Add your own talk to the library") {
                    showingUploadTalkSheet = true
                }
                HSActionRow(icon: "doc.richtext.fill", tint: HS.blue, title: "Upload RAMS", subtitle: "Add a risk assessment and method statement") {
                    showingAddRams = true
                }
                HSActionRow(icon: "folder.fill", tint: HS.navy, title: "Add H&S document", subtitle: "Safe isolation, COSHH, permits and more") {
                    showingAddOtherDoc = true
                }
                HSActionRow(
                    icon: "calendar.badge.clock",
                    tint: HS.violet,
                    title: "Scheduled toolbox talks",
                    subtitle: "Manage future talks and recipients",
                    badge: vm.scheduledIssues().isEmpty ? nil : "\(vm.scheduledIssues().count)"
                ) {
                    showingScheduledTalks = true
                }
            }
        }
    }

    @ViewBuilder
    private func assignedTalkCard(_ entry: (issue: HSToolboxIssue, signature: HSToolboxSignature)) -> some View {
        let talk = vm.libraryTalks.first(where: { $0.id == entry.issue.talkId })
        let signatures = vm.signatures(for: entry.issue.id)
        let signedCount = signatures.filter { $0.status == .signed }.count
        let isPending = entry.signature.status != .signed
        let overdue = isPending && isIssueOverdue(entry.issue)
        HSTalkCard(
            title: vm.issueDisplayTitle(entry.issue),
            reference: talk?.id ?? entry.issue.ramsDocumentId,
            trade: talk?.tradeLabel ?? vm.data.ramsDocuments.first(where: { $0.id == entry.issue.ramsDocumentId })?.trade,
            weekCommencing: entry.issue.ramsDocumentId == nil
                ? "W/C \(entry.issue.weekCommencing.organisationText())"
                : "Sent \(entry.issue.issuedAt.organisationText())",
            status: isPending ? (overdue ? .overdue : .awaiting) : .signed,
            signedProgress: (signedCount, signatures.count),
            primaryTitle: isPending ? "Sign now" : "View signed",
            primaryTone: isPending ? .green : .blue,
            primaryTitleWidths: ["Sign now", "View signed"],
            primaryAction: {
                if isPending { selectedIssueToSign = entry.issue } else { selectedIssueToView = entry.issue }
            },
            secondaryTitle: "Details",
            secondaryAction: { selectedIssueToTrack = entry.issue },
            onOpen: {
                if isPending { selectedIssueToSign = entry.issue } else { selectedIssueToView = entry.issue }
            }
        )
    }

    private var managerLibrary: some View {
        VStack(alignment: .leading, spacing: 0) {
            HSSearchField(placeholder: "Search \(max(vm.libraryTalks.count, 100))+ talks…", text: $talkSearchText)
                .padding(.top, 16)

            HSChipRow(
                chips: tradeFilters.map { HSChipRow<String>.Chip(id: $0, title: $0) },
                selection: $selectedTradeFilter
            )
            .padding(.top, 10)

            HStack(spacing: 10) {
                Button {
                    HSHaptic.tap()
                    downloadBlankTalkTemplate()
                } label: {
                    Label("Download blank template", systemImage: "arrow.down")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("projectHealthSafety.downloadBlankTemplate")
                .buttonStyle(HSGhostButton(tint: HS.blue))

                Button {
                    HSHaptic.tap()
                    showingUploadTalkSheet = true
                } label: {
                    Label("Upload your own", systemImage: "arrow.up.doc.fill")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("projectHealthSafety.uploadYourOwn")
                .buttonStyle(HSGhostButton(tint: HS.violet))
            }
            .padding(.top, 12)

            if groupedLibraryTalks.isEmpty {
                HSEmptyState(
                    icon: "books.vertical",
                    title: "No talks found",
                    message: "Try another search or trade filter, or upload your own talk.",
                    actionTitle: "Upload a talk",
                    action: { showingUploadTalkSheet = true }
                )
                .padding(.top, 16)
            } else {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groupedLibraryTalks, id: \.title) { group in
                        HSSectionHeader(title: groupHeaderTitle(group.title))
                        ForEach(group.talks, id: \.id) { talk in
                            HSLibraryRow(
                                title: talk.displayTitle,
                                reference: talk.id,
                                purpose: talk.purpose,
                                trade: talk.tradeLabel,
                                approved: talk.status == .approved,
                                isCustom: talk.isCustomUpload,
                                onOpen: { selectedTalkForPreview = talk },
                                onIssue: {
                                    selectedTalkForIssue = talk
                                    showingIssueSheet = true
                                }
                            )
                        }
                    }
                }
            }
        }
    }

    private func groupHeaderTitle(_ title: String) -> String {
        title
    }

    private var managerTracking: some View {
        VStack(alignment: .leading, spacing: 0) {
            let visible = vm.visibleIssues()
            let totals = vm.trackingSignOffTotals()
            HSSignOffHero(signed: totals.signed, total: totals.total, talkTitle: "All sent RAMS & talks")
                .padding(.top, 16)

            let mine = myAssignedIssueEntries()
            if !mine.isEmpty {
                HSSectionHeader(
                    title: "Assigned to me",
                    trailing: mine.count > 3 ? (showAllAssignedInTracking ? "Show less" : "See all") : nil,
                    trailingAction: { showAllAssignedInTracking.toggle() }
                )
                let visibleMine = showAllAssignedInTracking ? mine : Array(mine.prefix(3))
                VStack(spacing: HSMetric.rowGap) {
                    ForEach(visibleMine, id: \.issue.id) { entry in
                        assignedTalkCard(entry)
                    }
                }
            }

            HSSectionHeader(title: "Issued talks")
            if visible.isEmpty {
                HSEmptyState(
                    icon: "paperplane",
                    title: "Nothing sent yet",
                    message: "Send RAMS or issue a toolbox talk so signatures can be tracked. The percentage is signed signatures out of everyone those documents were sent to.",
                    actionTitle: "Issue a talk",
                    action: {
                        managerTab = .library
                        showingIssueSheet = true
                    }
                )
            } else {
                LazyVStack(spacing: HSMetric.rowGap) {
                    ForEach(visible, id: \.id) { issue in
                        let talk = vm.libraryTalks.first(where: { $0.id == issue.talkId })
                        let signatures = vm.signatures(for: issue.id)
                        let signedCount = signatures.filter { $0.status == .signed }.count
                        let overdue = isIssueOverdue(issue)
                        HSTalkCard(
                            title: vm.issueDisplayTitle(issue),
                            reference: talk?.id ?? issue.ramsDocumentId,
                            trade: talk?.tradeLabel ?? vm.data.ramsDocuments.first(where: { $0.id == issue.ramsDocumentId })?.trade,
                            weekCommencing: issue.ramsDocumentId == nil
                                ? "W/C \(issue.weekCommencing.organisationText())"
                                : "Sent \(issue.issuedAt.organisationText())",
                            status: issue.status == .completed ? .signed : (overdue ? .overdue : .awaiting),
                            signedProgress: (signedCount, signatures.count),
                            primaryTitle: "Open",
                            primaryTone: .teal,
                            primaryAction: { selectedIssueToTrack = issue },
                            onOpen: { selectedIssueToTrack = issue }
                        )
                    }
                }
            }
        }
    }

    private var managerRams: some View {
        VStack(alignment: .leading, spacing: 0) {
            HSSearchField(placeholder: "Search RAMS…", text: $ramsSearchText)
                .padding(.top, 16)
                .padding(.bottom, 12)
            HSSectionHeader(title: "RAMS")
            if !isOperative {
                Button {
                    HSHaptic.tap()
                    showingAddRams = true
                } label: {
                    Label("Upload RAMS", systemImage: "plus")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("projectHealthSafety.uploadRAMS")
                .buttonStyle(HSFilledButton(tone: .blue))
                .padding(.bottom, 12)
            }
            if vm.data.ramsDocuments.isEmpty {
                HSEmptyState(
                    icon: "doc.richtext",
                    title: "No RAMS yet",
                    message: "Upload a risk assessment and method statement so the team can preview and share it.",
                    actionTitle: isOperative ? nil : "Upload RAMS",
                    action: isOperative ? nil : { showingAddRams = true }
                )
            } else if filteredRamsDocuments.isEmpty {
                HSEmptyState(
                    icon: "magnifyingglass",
                    title: "No matching RAMS",
                    message: "Try a different title, trade, or file name."
                )
            } else {
                LazyVStack(spacing: HSMetric.rowGap) {
                    ForEach(filteredRamsDocuments, id: \.id) { doc in
                        // Web PR #227: every document row opens its file (View), or says "No file". The rest of the
                        // row still opens the details (send for signatures).
                        HStack(alignment: .center, spacing: 10) {
                        Button {
                            HSHaptic.tap()
                            selectedRamsDocument = doc
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                HSIconTile(systemName: "doc.richtext.fill", tint: HS.blue, size: 42)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(doc.title)
                                        .font(HSFont.cardTitle)
                                        .foregroundStyle(HS.ink)
                                        .hsNoClip(2)
                                    Text("\(doc.trade) · v\(doc.version)")
                                        .font(HSFont.meta)
                                        .foregroundStyle(HS.slate)
                                        .hsNoClip(1)
                                    Text(hsUploadedOnLabel(doc.uploadedAt))
                                        .font(HSFont.meta)
                                        .foregroundStyle(HS.slate2)
                                        .hsNoClip(1)
                                }
                                Spacer(minLength: 6)
                                HSBadge(text: doc.shownStatus.text, tone: doc.shownStatus.active ? .ok : .warn)
                            }
                        }
                        .accessibilityIdentifier("projectHealthSafety.row.\(doc.id).docRichtextFill")
                        .buttonStyle(HSPressStyle())
                        HSRowFileButton(fileURL: doc.storedFileURL, identifier: "projectHealthSafety.row.\(doc.id).view") { url in
                            presentDocumentPreview(HSDocumentPreviewItem(title: doc.title, remoteURL: url, noun: "RAMS"))
                        }
                        }
                        .hsTappableCard(padding: 14)
                    }
                }
            }
        }
    }

    private var managerOtherDocs: some View {
        VStack(alignment: .leading, spacing: 0) {
            HSSearchField(placeholder: "Search other documents…", text: $otherSearchText)
                .padding(.top, 16)
                .padding(.bottom, 12)
            HSSectionHeader(title: "Other H&S documents")
            if !isOperative {
                Button {
                    HSHaptic.tap()
                    showingAddOtherDoc = true
                } label: {
                    Label("Add trade / site doc", systemImage: "plus")
                        .frame(maxWidth: .infinity)
                }
                .accessibilityIdentifier("projectHealthSafety.addTradeSiteDoc")
                .buttonStyle(HSFilledButton(tone: .blue))
                .padding(.bottom, 12)
            }
            if vm.data.otherDocuments.isEmpty {
                HSEmptyState(
                    icon: "folder",
                    title: "No documents yet",
                    message: "Add Safe Isolation, COSHH, permits and other trade-specific files here.",
                    actionTitle: isOperative ? nil : "Add document",
                    action: isOperative ? nil : { showingAddOtherDoc = true }
                )
            } else if filteredOtherDocuments.isEmpty {
                HSEmptyState(
                    icon: "magnifyingglass",
                    title: "No matching documents",
                    message: "Try a different title, trade, or file name."
                )
            } else {
                LazyVStack(spacing: HSMetric.rowGap) {
                    ForEach(filteredOtherDocuments, id: \.id) { doc in
                        HStack(alignment: .center, spacing: 10) {
                        Button {
                            HSHaptic.tap()
                            selectedOtherDocument = doc
                        } label: {
                            HStack(alignment: .top, spacing: 12) {
                                HSIconTile(systemName: "folder.fill", tint: HS.navy, size: 42)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(doc.title)
                                        .font(HSFont.cardTitle)
                                        .foregroundStyle(HS.ink)
                                        .hsNoClip(2)
                                    Text((doc.trade ?? "General") + " · " + doc.category.replacingOccurrences(of: "_", with: " ").capitalized)
                                        .font(HSFont.meta)
                                        .foregroundStyle(HS.slate)
                                        .hsNoClip(1)
                                    Text(hsUploadedOnLabel(doc.uploadedAt))
                                        .font(HSFont.meta)
                                        .foregroundStyle(HS.slate2)
                                        .hsNoClip(1)
                                }
                                Spacer(minLength: 6)
                            }
                        }
                        .accessibilityIdentifier("projectHealthSafety.row.\(doc.id).folderFill")
                        .buttonStyle(HSPressStyle())
                        HSRowFileButton(fileURL: doc.storedFileURL, identifier: "projectHealthSafety.row.\(doc.id).view") { url in
                            presentDocumentPreview(HSDocumentPreviewItem(title: doc.title, remoteURL: url, noun: "document"))
                        }
                        }
                        .hsTappableCard(padding: 14)
                    }
                }
            }
        }
    }

    private var operativeContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            let pendingCount = talksToSignCount
            if pendingCount > 0 {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundStyle(HS.amber)
                    Text("\(pendingCount) toolbox talk\(pendingCount == 1 ? "" : "s") to sign")
                        .font(HSFont.cardTitle)
                        .foregroundStyle(HS.ink)
                        .hsNoClip(2)
                }
                .hsCard()
                .padding(.top, 12)
            }

            switch operativeTab {
            case .toolbox:
                operativeToolboxList
            case .rams:
                managerRams
            case .other:
                managerOtherDocs
            }
        }
    }

    private var operativeToolboxList: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !availableOperativeWeeks.isEmpty {
                HSChipRow(
                    chips: availableOperativeWeeks.map { week in
                        HSChipRow<Date>.Chip(id: week, title: week.organisationText())
                    },
                    selection: Binding(
                        get: { operativeWeekFilter ?? availableOperativeWeeks.first ?? Date() },
                        set: { operativeWeekFilter = $0 }
                    )
                )
                .padding(.top, 12)
            }

            let mine = myIdKeys
            let signatureIds = talksToSign(mine)?.signatureIds ?? [:]
            let filteredIssues = vm.visibleIssues().filter { issue in
                let assigned = vm.signatures(for: issue.id).contains(where: { mine.contains(ProjectHealthSafetyViewModel.idKey($0.userId)) })
                guard assigned else { return false }
                guard let week = operativeWeekFilter else { return true }
                let issueWeek = OrganizationRulebookContext.calendar.dateInterval(of: .weekOfYear, for: issue.weekCommencing)?.start
                return issueWeek == week
            }

            HSSectionHeader(title: "Your talks")
            if filteredIssues.isEmpty {
                HSEmptyState(
                    icon: "checkmark.seal",
                    title: "No talks this week",
                    message: "When a toolbox talk is issued to you, it will show here to preview, download and sign."
                )
            } else {
                VStack(spacing: HSMetric.rowGap) {
                    ForEach(filteredIssues, id: \.id) { issue in
                        let talk = vm.libraryTalks.first(where: { $0.id == issue.talkId })
                        let isPending = mySignature(on: issue.id, mine: mine, signatureIds: signatureIds)?.status != .signed
                        let overdue = isPending && isIssueOverdue(issue)
                        HSTalkCard(
                            title: vm.issueDisplayTitle(issue),
                            reference: talk?.id ?? issue.ramsDocumentId,
                            trade: talk?.tradeLabel ?? vm.data.ramsDocuments.first(where: { $0.id == issue.ramsDocumentId })?.trade,
                            weekCommencing: issue.ramsDocumentId == nil
                                ? "W/C \(issue.weekCommencing.organisationText())"
                                : "Sent \(issue.issuedAt.organisationText())",
                            status: isPending ? (overdue ? .overdue : .awaiting) : .signed,
                            primaryTitle: isPending ? "Open to sign" : "View signed",
                            primaryTone: isPending ? .green : .blue,
                            primaryTitleWidths: ["Open to sign", "View signed"],
                            primaryAction: {
                                if isPending { selectedIssueToSign = issue } else { selectedIssueToView = issue }
                            },
                            onOpen: {
                                if isPending { selectedIssueToSign = issue } else { selectedIssueToView = issue }
                            }
                        )
                    }
                }
            }
        }
    }
}

private struct HSIssueTalkSheet: View {
    let talks: [HSToolboxTalk]
    let order: RulebookToolboxOrder
    let preselectedTalkId: String?
    let liveRecipientUserIds: Set<String>
    let onIssue: (HSToolboxTalk, Date, [String]) -> Void
    @EnvironmentObject var userStore: UserStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTalkId: String?
    @State private var issueDate = Date()
    @State private var recipientSearch = ""
    @State private var talkSearch = ""
    @State private var selectedTalkTrade = "All"
    @State private var showLibraryPicker = false
    @State private var showDatePicker = false
    @State private var selectedTrade = "All"
    @State private var selectedRecipientIds: Set<String> = []

    private var talkTradeFilters: [String] {
        var set = Set<String>(["All", "General"])
        for talk in talks where !talk.isGeneral {
            for trade in talk.trades where !trade.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                set.insert(trade)
            }
        }
        return ["All", "General"] + set.filter { $0 != "All" && $0 != "General" }.sorted()
    }

    private var filteredTalks: [HSToolboxTalk] {
        let found = talks.filter { talk in
            let search = talkSearch.trimmingCharacters(in: .whitespacesAndNewlines)
            let matchesSearch = search.isEmpty
                || talk.displayTitle.localizedCaseInsensitiveContains(search)
                || talk.purpose.localizedCaseInsensitiveContains(search)
            guard matchesSearch else { return false }
            switch selectedTalkTrade {
            case "All":
                return true
            case "General":
                return talk.isGeneral
            default:
                return talk.trades.contains(where: { $0.caseInsensitiveCompare(selectedTalkTrade) == .orderedSame })
            }
        }
        return order.sorted(found, id: { $0.id })
    }

    private var availableTrades: [String] {
        let set = Set(
            userStore.organizationUsers
                .filter { $0.isActive && isEligibleRecipient($0) && ToolboxRecipients.canBeSentATalk($0) }
                .map { StaffTradeType.displayLabel(presetRaw: $0.tradeTypePreset, custom: $0.tradeTypeCustom) }
        )
        return ["All", "Live"] + set.sorted()
    }

    private var filteredRecipients: [AppUser] {
        userStore.organizationUsers.filter { user in
            guard user.isActive && isEligibleRecipient(user) && ToolboxRecipients.canBeSentATalk(user) else { return false }
            let trade = StaffTradeType.displayLabel(presetRaw: user.tradeTypePreset, custom: user.tradeTypeCustom)
            let tradeMatch: Bool
            if selectedTrade == "All" {
                tradeMatch = true
            } else if selectedTrade == "Live" {
                tradeMatch = liveRecipientUserIds.contains(user.id)
            } else {
                tradeMatch = trade.caseInsensitiveCompare(selectedTrade) == .orderedSame
            }
            let searchText = recipientSearch.trimmingCharacters(in: .whitespacesAndNewlines)
            let searchMatch = searchText.isEmpty || user.fullName.localizedCaseInsensitiveContains(searchText)
            return tradeMatch && searchMatch
        }
    }

    private func isEligibleRecipient(_ user: AppUser) -> Bool {
        user.permissions.operativeMode || user.permissions.manager || user.permissions.adminAccess || user.role == .admin || user.isSuperAdmin
    }

    private var selectedTalk: HSToolboxTalk? {
        guard let selectedTalkId else { return nil }
        return talks.first(where: { $0.id == selectedTalkId })
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Selected toolbox talk")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(HS.slate2)
                            .textCase(.uppercase)
                        if let selectedTalk {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(selectedTalk.title)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(HS.ink)
                                Text(selectedTalk.isGeneral ? "General" : selectedTalk.trades.joined(separator: ", "))
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(HS.blue)
                                Text(selectedTalk.purpose)
                                    .font(.system(size: 12))
                                    .foregroundStyle(HS.slate)
                                    .lineLimit(2)
                            }
                            .hsCard(padding: 12)
                        } else {
                            Text("Select a toolbox talk from the library to continue.")
                                .font(.system(size: 12))
                                .foregroundStyle(HS.slate)
                                .hsCard(padding: 12)
                        }

                        Button("View Library") {
                            showLibraryPicker.toggle()
                        }
                        .accessibilityIdentifier("hsIssueTalk.viewLibrary")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(HS.blue)

                        if showLibraryPicker {
                            HStack(spacing: 8) {
                                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                                TextField("Search toolbox talks", text: $talkSearch)
                                    .accessibilityIdentifier("hsIssueTalk.searchToolboxTalks")
                                    .textInputAutocapitalization(.never)
                            }
                            .hsCard(padding: 10)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(talkTradeFilters, id: \.self) { filter in
                                        Button(filter) { selectedTalkTrade = filter }
                                            .accessibilityIdentifier("hsIssueTalk.row.\(filter).\(AccessibilityID.token(filter))")
                                            .font(.system(size: 12, weight: .medium))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(selectedTalkTrade == filter ? HS.teal : HS.card)
                                            .foregroundStyle(selectedTalkTrade == filter ? .white : HS.slate)
                                            .clipShape(Capsule())
                                    }
                                }
                            }
                            ScrollView {
                                LazyVStack(spacing: 8) {
                                    ForEach(filteredTalks, id: \.id) { talk in
                                        Button {
                                            selectedTalkId = talk.id
                                            showLibraryPicker = false
                                        } label: {
                                            HStack(alignment: .top, spacing: 10) {
                                                VStack(alignment: .leading, spacing: 4) {
                                                    Text(talk.displayTitle)
                                                        .font(.system(size: 14, weight: .semibold))
                                                        .foregroundStyle(HS.ink)
                                                        .multilineTextAlignment(.leading)
                                                    Text(talk.isGeneral ? "General" : talk.trades.joined(separator: ", "))
                                                        .font(.system(size: 11, weight: .medium))
                                                        .foregroundStyle(HS.blue)
                                                    Text(talk.purpose)
                                                        .font(.system(size: 12))
                                                        .foregroundStyle(HS.slate)
                                                        .lineLimit(2)
                                                }
                                                Spacer(minLength: 0)
                                                Image(systemName: selectedTalkId == talk.id ? "checkmark.circle.fill" : "circle")
                                                    .foregroundStyle(selectedTalkId == talk.id ? HS.teal : HS.slate2)
                                            }
                                            .padding(12)
                                            .hsCard(padding: 12)
                                        }
                                        .accessibilityIdentifier("hsIssueTalk.row.\(talk.id).general")
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            .frame(maxHeight: 220)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Date")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(HS.slate2)
                            .textCase(.uppercase)
                        Button {
                            showDatePicker.toggle()
                        } label: {
                            HStack {
                                Text(issueDate.organisationText())
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(HS.ink)
                                Spacer()
                                Image(systemName: showDatePicker ? "chevron.up" : "chevron.down")
                                    .foregroundStyle(HS.slate2)
                            }
                            .padding(12)
                            .background(HS.card)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .accessibilityIdentifier("hsIssueTalk.chevronUp")
                        .buttonStyle(.plain)
                        if showDatePicker {
                            DatePicker("Date", selection: $issueDate, displayedComponents: .date)
                                .onDayPicked(issueDate) { showDatePicker = false }
                                .environment(\.calendar, OrganizationRulebookContext.calendar)
                                .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                                .accessibilityIdentifier("hsIssueTalk.date")
                                .labelsHidden()
                                .datePickerStyle(.graphical)
                                .padding(8)
                                .background(HS.card)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Choose recipients")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(HS.slate2)
                            .textCase(.uppercase)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(availableTrades, id: \.self) { trade in
                                    Button(trade) { selectedTrade = trade }
                                        .accessibilityIdentifier("hsIssueTalk.row.\(trade).\(AccessibilityID.token(trade))")
                                        .font(.system(size: 12, weight: .medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(selectedTrade == trade ? HS.teal : HS.card)
                                        .foregroundStyle(selectedTrade == trade ? .white : HS.slate)
                                        .clipShape(Capsule())
                                }
                            }
                        }
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField("Search operative", text: $recipientSearch)
                                .accessibilityIdentifier("hsIssueTalk.searchOperative")
                                .textInputAutocapitalization(.never)
                        }
                        .hsCard(padding: 10)
                        Button("Select all in trade") {
                            selectedRecipientIds.formUnion(filteredRecipients.map(\.id))
                        }
                        .accessibilityIdentifier("hsIssueTalk.selectAllInTrade")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(HS.teal)
                        ScrollView {
                            VStack(spacing: 8) {
                                ForEach(filteredRecipients, id: \.id) { user in
                                    let isSelected = selectedRecipientIds.contains(user.id)
                                    Button {
                                        if isSelected {
                                            selectedRecipientIds.remove(user.id)
                                        } else {
                                            selectedRecipientIds.insert(user.id)
                                        }
                                    } label: {
                                        HStack {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(user.fullName)
                                                    .font(.system(size: 14, weight: .semibold))
                                                    .foregroundStyle(HS.ink)
                                                Text(StaffTradeType.displayLabel(presetRaw: user.tradeTypePreset, custom: user.tradeTypeCustom))
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(HS.slate)
                                            }
                                            Spacer()
                                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                                .foregroundStyle(isSelected ? HS.teal : HS.slate2)
                                        }
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 8)
                                        .background(HS.card)
                                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .accessibilityIdentifier("hsIssueTalk.row.\(user.id)")
                                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .frame(maxHeight: 220)
                        if !selectedRecipientIds.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("Names Selected Recipients")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(HS.slate2)
                                ForEach(userStore.organizationUsers.filter { selectedRecipientIds.contains($0.id) }, id: \.id) { user in
                                    HStack(spacing: 8) {
                                        Text(user.fullName)
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(HS.ink)
                                        Spacer()
                                        Button {
                                            selectedRecipientIds.remove(user.id)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .foregroundStyle(HS.red)
                                                .font(.system(size: 17, weight: .bold))
                                        }
                                        .accessibilityIdentifier("hsIssueTalk.row.\(user.id).clear")
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                                    .background(HS.card)
                                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }
                            }
                            .hsCard(padding: 10)
                        }
                    }

                    Button {
                        guard let selectedTalkId, let talk = talks.first(where: { $0.id == selectedTalkId }) else { return }
                        onIssue(talk, issueDate, Array(selectedRecipientIds))
                        dismiss()
                    } label: {
                        Text("Issue to \(selectedRecipientIds.count) operative\(selectedRecipientIds.count == 1 ? "" : "s")")
                            .frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("hsIssueTalk.issueToOperative")
                    .buttonStyle(HSFilledButton(tone: .teal))
                    .disabled(selectedTalkId == nil || selectedRecipientIds.isEmpty)
                    .opacity((selectedTalkId == nil || selectedRecipientIds.isEmpty) ? 0.45 : 1)
                }
                .padding(16)
            }
            .background(HS.bg.ignoresSafeArea())
            .navigationTitle("Issue Toolbox Talk")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .onAppear {
                if selectedTalkId == nil {
                    // The talk chosen on opening is still the newest upload (else the first built-in talk), not the
                    // first in the list.
                    selectedTalkId = preselectedTalkId ?? ToolboxTalkLibrary.uploadsFirst(talks).first?.id
                }
                showLibraryPicker = false
                if selectedTalkTrade == "All",
                   let selectedTalkId,
                   let talk = talks.first(where: { $0.id == selectedTalkId }),
                   !talk.isGeneral,
                   let firstTrade = talk.trades.first,
                   !firstTrade.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    selectedTalkTrade = firstTrade
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("hsIssueTalk.cancel")
                }
            }
        }
    }
}

private struct HSToolboxTalkDetailView: View {
    let talk: HSToolboxTalk
    let onIssue: () -> Void
    let onDownload: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var remotePreview: HSDocumentPreviewItem?
    @State private var presentedReport: FileReportTarget?

    /// Only an uploaded talk has a file someone else may have shared.
    private var reportTarget: FileReportTarget? {
        guard talk.isCustomUpload, let fileURL = talk.fileURL else { return nil }
        return FileReportTarget(surface: "health_safety", parentId: talk.id, fileRef: fileURL)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: HSMetric.rowGap) {
                    VStack(alignment: .leading, spacing: 8) {
                        HSBadge(
                            text: talk.isCustomUpload ? "Your upload · \(talk.id)" : "Library · \(talk.id)",
                            tone: talk.isCustomUpload ? .scheduled : .ok
                        )
                        Text(talk.displayTitle)
                            .font(HSFont.heroTitle)
                            .foregroundStyle(HS.ink)
                            .hsNoClip(3)
                        Text(talk.tradeLabel)
                            .font(HSFont.meta)
                            .foregroundStyle(HS.blue)
                    }
                    .hsCard()

                    VStack(alignment: .leading, spacing: 8) {
                        Text(talk.isCustomUpload ? "About this talk" : "Purpose")
                            .font(HSFont.sectionLabel)
                            .tracking(0.9)
                            .foregroundStyle(HS.slate2)
                        Text(talk.purpose)
                            .font(HSFont.body)
                            .foregroundStyle(HS.ink)
                            .hsNoClip(8)
                    }
                    .hsCard()

                    if !talk.isCustomUpload, !talk.keyPoints.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Key points")
                                .font(HSFont.sectionLabel)
                                .tracking(0.9)
                                .foregroundStyle(HS.slate2)
                            ForEach(Array(talk.keyPoints.enumerated()), id: \.offset) { index, point in
                                HStack(alignment: .top, spacing: 8) {
                                    Text("\(index + 1).")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(HS.teal)
                                    Text(point)
                                        .font(HSFont.body)
                                        .foregroundStyle(HS.ink)
                                        .hsNoClip(4)
                                }
                            }
                        }
                        .hsCard()
                    }

                    if talk.isCustomUpload {
                        Text("The file you uploaded is the talk that will be issued, previewed, downloaded and signed against.")
                            .font(HSFont.meta)
                            .foregroundStyle(HS.slate)
                            .hsNoClip(3)
                    }

                    VStack(spacing: 10) {
                        Button(action: onIssue) {
                            Label("Issue", systemImage: "paperplane.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .accessibilityIdentifier("hsToolboxTalkDetail.issue")
                        .buttonStyle(HSFilledButton(tone: .teal))

                        Button {
                            HSHaptic.tap()
                            if talk.isCustomUpload, let remote = talk.storedFileURL {
                                remotePreview = HSDocumentPreviewItem(title: talk.displayTitle, remoteURL: remote, noun: "toolbox talk")
                            } else {
                                onDownload()
                            }
                        } label: {
                            Label(talk.isCustomUpload ? "Preview / download original file" : "Download", systemImage: "arrow.down.circle.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .accessibilityIdentifier("hsToolboxTalkDetail.toolboxTalk")
                        .buttonStyle(HSGhostButton(tint: HS.blue))
                        .contextMenu {
                            if let reportTarget {
                                FileReportMenuButton(target: reportTarget, presented: $presentedReport)
                            }
                        }
                    }
                }
                .padding(16)
            }
            .hsScreen()
            .navigationTitle("Toolbox Talk")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("hsToolboxTalkDetail.close")
                }
                ToolbarItem(placement: .primaryAction) {
                    if let reportTarget {
                        Menu {
                            FileReportMenuButton(target: reportTarget, presented: $presentedReport)
                        } label: {
                            Image(systemName: "ellipsis.circle")
                                .foregroundStyle(.white)
                        }
                        .accessibilityLabel("More")
                        .accessibilityIdentifier("hsToolboxTalkDetail.more")
                    }
                }
            }
            .sheet(item: $remotePreview) { item in
                InAppRemoteDocumentViewer(source: item.source, title: item.title, noun: item.noun)
            }
            .fileReportSheet($presentedReport)
        }
    }
}

private struct HSScheduledTalksView: View {
    let issues: [HSToolboxIssue]
    let talksById: [String: HSToolboxTalk]
    let usersById: [String: AppUser]
    let onCancelIssue: (HSToolboxIssue) -> Void
    let onAddRecipients: (HSToolboxIssue, [String]) -> Void
    let onRemoveRecipient: (HSToolboxIssue, String) -> Void
    let liveRecipientUserIds: Set<String>

    var body: some View {
        NavigationStack {
            List {
                if issues.isEmpty {
                    Section {
                        Text("No scheduled toolbox talks.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(issues, id: \.id) { issue in
                        NavigationLink {
                            HSScheduledTalkDetailView(
                                issue: issue,
                                talk: talksById[issue.talkId],
                                usersById: usersById,
                                onCancelIssue: { onCancelIssue(issue) },
                                onAddRecipients: { onAddRecipients(issue, $0) },
                                onRemoveRecipient: { onRemoveRecipient(issue, $0) },
                                liveRecipientUserIds: liveRecipientUserIds
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(talksById[issue.talkId]?.title ?? "Toolbox talk")
                                    .font(.system(size: 14, weight: .semibold))
                                if let publishAt = issue.publishAt {
                                    Text("Scheduled for \(publishAt.organisationText(time: .shortened))")
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                                Text("\(issue.recipientUserIds.count) recipient\(issue.recipientUserIds.count == 1 ? "" : "s")")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                            .accessibilityIdentifier("hsScheduledTalks.row.\(issue.id).toolboxTalk")
                    }
                }
            }
            .navigationTitle("Scheduled Toolbox Talks")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
        }
    }
}

private struct HSScheduledTalkDetailView: View {
    let issue: HSToolboxIssue
    let talk: HSToolboxTalk?
    let usersById: [String: AppUser]
    let onCancelIssue: () -> Void
    let onAddRecipients: ([String]) -> Void
    let onRemoveRecipient: (String) -> Void
    let liveRecipientUserIds: Set<String>

    @EnvironmentObject var userStore: UserStore
    @Environment(\.dismiss) private var dismiss
    @State private var recipientSearch = ""
    @State private var selectedTrade = "All"
    @State private var pendingAdds: Set<String> = []

    private var availableTrades: [String] {
        let set = Set(
            userStore.organizationUsers
                .filter { $0.isActive && ToolboxRecipients.canBeSentATalk($0) }
                .map { StaffTradeType.displayLabel(presetRaw: $0.tradeTypePreset, custom: $0.tradeTypeCustom) }
        )
        return ["All", "Live"] + set.sorted()
    }

    private var candidateUsers: [AppUser] {
        userStore.organizationUsers
            .filter { $0.isActive && ToolboxRecipients.canBeSentATalk($0) }
            .filter { !issue.recipientUserIds.contains($0.id) }
            .filter { user in
                if selectedTrade == "All" { return true }
                if selectedTrade == "Live" { return liveRecipientUserIds.contains(user.id) }
                let trade = StaffTradeType.displayLabel(presetRaw: user.tradeTypePreset, custom: user.tradeTypeCustom)
                return trade.caseInsensitiveCompare(selectedTrade) == .orderedSame
            }
            .filter { user in
                let q = recipientSearch.trimmingCharacters(in: .whitespacesAndNewlines)
                return q.isEmpty || user.fullName.localizedCaseInsensitiveContains(q)
            }
    }

    var body: some View {
        List {
            Section("Summary") {
                Text(talk?.title ?? "Toolbox talk")
                Text(talk?.purpose ?? "No summary available.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                if let publishAt = issue.publishAt {
                    Text("Scheduled for \(publishAt.organisationText(time: .shortened))")
                        .font(.system(size: 12, weight: .semibold))
                }
            }

            Section("Recipients") {
                ForEach(issue.recipientUserIds, id: \.self) { userId in
                    let user = usersById[userId]
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(user?.fullName ?? user?.email ?? userId)
                            Text(StaffTradeType.displayLabel(presetRaw: user?.tradeTypePreset ?? "", custom: user?.tradeTypeCustom))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            onRemoveRecipient(userId)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.red)
                        }
                        .accessibilityIdentifier("hsScheduledTalkDetail.row.\(userId).clear")
                        .buttonStyle(.plain)
                    }
                }
            }

            Section("Add Recipients") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(availableTrades, id: \.self) { trade in
                            Button(trade) { selectedTrade = trade }
                                .accessibilityIdentifier("hsScheduledTalkDetail.row.\(trade).\(AccessibilityID.token(trade))")
                                .font(.system(size: 12, weight: .medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(selectedTrade == trade ? HS.teal : HS.card)
                                .foregroundStyle(selectedTrade == trade ? .white : HS.slate)
                                .clipShape(Capsule())
                        }
                    }
                }
                TextField("Search users in organization", text: $recipientSearch)
                    .accessibilityIdentifier("hsScheduledTalkDetail.searchUsersInOrganization")
                    .textInputAutocapitalization(.never)
                ForEach(candidateUsers, id: \.id) { user in
                    let selected = pendingAdds.contains(user.id)
                    Button {
                        if selected { pendingAdds.remove(user.id) } else { pendingAdds.insert(user.id) }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(user.fullName)
                                Text(StaffTradeType.displayLabel(presetRaw: user.tradeTypePreset, custom: user.tradeTypeCustom))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected ? HS.teal : HS.slate2)
                        }
                        // 1.39.0 (owner request 11 Nov, UI only): the whole row, gaps included, selects.
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("hsScheduledTalkDetail.row.\(user.id)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .buttonStyle(.plain)
                }
                Button("Add Selected Recipients") {
                    onAddRecipients(Array(pendingAdds))
                    pendingAdds.removeAll()
                }
                .accessibilityIdentifier("hsScheduledTalkDetail.addSelectedRecipients")
                .disabled(pendingAdds.isEmpty)
            }

            Section("Actions") {
                Button("Cancel Toolbox Talk", role: .destructive) {
                    onCancelIssue()
                    dismiss()
                }
                    .accessibilityIdentifier("hsScheduledTalkDetail.cancelToolboxTalk")
            }
        }
        .navigationTitle("Scheduled Talk")
        .navigationBarTitleDisplayMode(.inline)
        .ppNavyNavigationBar()
    }
}

/// A RAMS whose "Send for signatures" sheet is open. `issueId`: the id its request gets, made once when the sheet opens.
private struct HSRamsToSend: Identifiable {
    let document: HSRamsDocument
    let issueId = UUID().uuidString
    var id: String { document.id }
}

private struct HSAddRecipientsSheet: View {
    var heading: String = "Send to further operatives"
    var intro: String = "Select additional recipients for this toolbox talk. Existing recipients are excluded."
    let currentRecipientUserIds: Set<String>
    let liveRecipientUserIds: Set<String>
    /// Who is booked on the job, when it is a RAMS that is sent: the list is then the rulebook's `ramsRecipientChoices`,
    /// people who can sign. Nil for a toolbox talk.
    var ramsJob: RulebookJSONBox? = nil
    let onSave: ([String]) -> Void

    @EnvironmentObject var userStore: UserStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedTrade = "All"
    @State private var searchText = ""
    @State private var selectedRecipientIds: Set<String> = []

    /// The chips and the people under the chosen one.
    private var choices: RulebookRamsRecipients {
        guard let ramsJob else {
            return RulebookRamsRecipients(trades: availableTrades, people: candidates.map { user in
                RulebookRamsRecipients.Person(
                    userId: user.id,
                    name: user.fullName,
                    trade: StaffTradeType.displayLabel(presetRaw: user.tradeTypePreset, custom: user.tradeTypeCustom)
                )
            })
        }
        return ToolboxRecipients.ramsChoices(
            users: userStore.organizationUsers,
            job: ramsJob,
            alreadySentUserIds: currentRecipientUserIds,
            search: searchText,
            trade: selectedTrade
        )
    }

    private var availableTrades: [String] {
        let set = Set(
            userStore.organizationUsers
                .filter { $0.isActive && ToolboxRecipients.canBeSentATalk($0) }
                .map { StaffTradeType.displayLabel(presetRaw: $0.tradeTypePreset, custom: $0.tradeTypeCustom) }
        )
        return ["All", "Live"] + set.sorted()
    }

    private var candidates: [AppUser] {
        userStore.organizationUsers.filter { user in
            guard user.isActive, ToolboxRecipients.canBeSentATalk(user) else { return false }
            guard !currentRecipientUserIds.contains(user.id) else { return false }
            let searchMatch = searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || user.fullName.localizedCaseInsensitiveContains(searchText)
            guard searchMatch else { return false }
            if selectedTrade == "All" { return true }
            if selectedTrade == "Live" { return liveRecipientUserIds.contains(user.id) }
            let trade = StaffTradeType.displayLabel(presetRaw: user.tradeTypePreset, custom: user.tradeTypeCustom)
            return trade.caseInsensitiveCompare(selectedTrade) == .orderedSame
        }
    }

    var body: some View {
        let choices = self.choices
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(heading)
                        .font(.system(size: 22, weight: .bold))
                    Text(intro)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)

                    Text("Filter recipients by trade")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(HS.slate2)
                        .textCase(.uppercase)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(choices.trades, id: \.self) { trade in
                                Button(trade) { selectedTrade = trade }
                                    .accessibilityIdentifier("hsAddRecipients.row.\(trade).\(AccessibilityID.token(trade))")
                                    .font(.system(size: 12, weight: .medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(selectedTrade == trade ? HS.teal : HS.card)
                                    .foregroundStyle(selectedTrade == trade ? .white : HS.slate)
                                    .clipShape(Capsule())
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search operative", text: $searchText)
                            .accessibilityIdentifier("hsAddRecipients.searchOperative")
                            .textInputAutocapitalization(.never)
                    }
                    .hsCard(padding: 10)

                    Button("Select all in trade") {
                        selectedRecipientIds.formUnion(choices.people.map(\.userId))
                    }
                    .accessibilityIdentifier("hsAddRecipients.selectAllInTrade")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(HS.teal)

                    VStack(spacing: 8) {
                        ForEach(choices.people, id: \.userId) { person in
                            let isSelected = selectedRecipientIds.contains(person.userId)
                            Button {
                                if isSelected { selectedRecipientIds.remove(person.userId) } else { selectedRecipientIds.insert(person.userId) }
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(person.name)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(HS.ink)
                                        Text(person.trade)
                                            .font(.system(size: 11))
                                            .foregroundStyle(HS.slate)
                                    }
                                    Spacer()
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(isSelected ? HS.teal : HS.slate2)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(HS.card)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .accessibilityIdentifier("hsAddRecipients.row.\(person.userId)")
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .buttonStyle(.plain)
                        }
                    }

                    Button {
                        onSave(Array(selectedRecipientIds))
                        dismiss()
                    } label: {
                        Text("Add \(selectedRecipientIds.count) recipient\(selectedRecipientIds.count == 1 ? "" : "s")")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .accessibilityIdentifier("hsAddRecipients.addRecipient")
                    .buttonStyle(FilledButtonStyle(tone: .teal))
                    .disabled(selectedRecipientIds.isEmpty)
                    .opacity(selectedRecipientIds.isEmpty ? 0.5 : 1)
                }
                .padding(16)
            }
            .background(HS.bg.ignoresSafeArea())
            .navigationTitle("Add Recipients")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("hsAddRecipients.cancel")
                }
            }
        }
    }
}

private struct HSShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct HSDocumentShareSheet: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

private struct HSTrackIssueView: View {
    let issue: HSToolboxIssue
    let talk: HSToolboxTalk?
    var displayTitle: String? = nil
    let signatures: [HSToolboxSignature]
    let onSendReminder: () -> Void
    let onViewSignedTalk: () -> Void
    let onRemoveIssue: () -> Void
    let onSendToFurtherOperatives: () -> Void
    @EnvironmentObject var userStore: UserStore
    @Environment(\.dismiss) private var dismiss

    private var signed: [HSToolboxSignature] { signatures.filter { $0.status == .signed } }
    private var pending: [HSToolboxSignature] { signatures.filter { $0.status != .signed } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HSSignOffHero(
                        signed: signed.count,
                        total: signatures.count,
                        talkTitle: displayTitle ?? talk?.title ?? "RAMS"
                    )
                    .padding(.top, 8)

                    HSSectionHeader(title: "Signed", trailing: signed.isEmpty ? nil : "\(signed.count)")
                    if signed.isEmpty {
                        Text("No signatures yet.")
                            .font(HSFont.meta)
                            .foregroundStyle(HS.slate)
                            .hsCard()
                    } else {
                        HSRowGroup {
                            ForEach(Array(signed.enumerated()), id: \.element.id) { index, signature in
                                let user = userStore.organizationUsers.first(where: { $0.id == signature.userId })
                                HSOperativeRow(
                                    name: user?.fullName.isEmpty == false ? (user?.fullName ?? signature.userId) : (user?.email ?? signature.userId),
                                    trade: user?.displayTradeType ?? "",
                                    detail: signature.signedAt.map { "Signed \(HSTalkSignatureTimestamp.dateLine($0)) \(HSTalkSignatureTimestamp.timeLine($0))" },
                                    state: .signed
                                )
                                if index < signed.count - 1 { HSDivider() }
                            }
                        }
                    }

                    if !pending.isEmpty {
                        HSSectionHeader(title: "Awaiting", trailing: "\(pending.count)")
                        HSRowGroup {
                            ForEach(Array(pending.enumerated()), id: \.element.id) { index, signature in
                                let user = userStore.organizationUsers.first(where: { $0.id == signature.userId })
                                HSOperativeRow(
                                    name: user?.fullName.isEmpty == false ? (user?.fullName ?? signature.userId) : (user?.email ?? signature.userId),
                                    trade: user?.displayTradeType ?? "",
                                    state: .pending
                                )
                                if index < pending.count - 1 { HSDivider() }
                            }
                        }
                    }

                    HSSectionHeader(title: "Actions")
                    VStack(spacing: HSMetric.rowGap) {
                        HSActionRow(
                            icon: talk?.isCustomUpload == true ? "signature" : "doc.richtext.fill",
                            tint: HS.blue,
                            title: "View signed toolbox talk",
                            subtitle: talk?.isCustomUpload == true
                                ? "Open the custom talk signature sheet"
                                : "Preview or download the signed talk PDF",
                            action: { dismissThenPerform(onViewSignedTalk) }
                        )
                        HSActionRow(
                            icon: "person.badge.plus",
                            tint: HS.teal,
                            title: "Send to further operatives",
                            subtitle: "Add more people to this issue",
                            action: { dismissThenPerform(onSendToFurtherOperatives) }
                        )
                        HSActionRow(
                            icon: "bell.fill",
                            tint: HS.amber,
                            title: "Remind pending",
                            subtitle: "Notify people who have not signed yet",
                            action: onSendReminder
                        )
                    }
                }
                .padding(.horizontal, HSMetric.screenPad)
                .padding(.bottom, 24)
            }
            .hsScreen()
            .navigationTitle("Sign-off tracking")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("hsTrackIssue.close")
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Remove", role: .destructive) {
                        onRemoveIssue()
                        dismiss()
                    }
                        .accessibilityIdentifier("hsTrackIssue.remove")
                }
            }
        }
    }

    private func dismissThenPerform(_ action: @escaping () -> Void) {
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            action()
        }
    }
}

private struct HSSignTalkView: View {
    let issue: HSToolboxIssue
    let talk: HSToolboxTalk?
    var rams: HSRamsDocument? = nil
    /// Set while signing cannot be saved now (offline, RULEBOOK §2): Submit is off and this says why.
    var offlineBlockedMessage: String? = nil
    let onSubmit: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var readConfirmed = false
    @State private var signatureImageData: Data?
    @State private var documentPreview: HSDocumentPreviewItem?
    @State private var shareURL: IdentifiableURL?
    @State private var presentedReport: FileReportTarget?

    private var canSubmit: Bool { readConfirmed && signatureImageData != nil && offlineBlockedMessage == nil }

    /// The uploaded RAMS or talk file being signed against. Library talks are generated, not uploaded.
    private var reportTarget: FileReportTarget? {
        if let rams, let fileURL = rams.fileURL {
            return FileReportTarget(surface: "health_safety", parentId: rams.id, fileRef: fileURL, fileName: rams.fileName ?? "")
        }
        if let talk, talk.isCustomUpload, let fileURL = talk.fileURL {
            return FileReportTarget(surface: "health_safety", parentId: talk.id, fileRef: fileURL)
        }
        return nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: HSMetric.rowGap) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(talk?.title ?? rams?.title ?? "Sign-off")
                            .font(HSFont.heroTitle)
                            .foregroundStyle(HS.ink)
                            .hsNoClip(3)
                        Text(rams == nil
                             ? "W/C \(issue.weekCommencing.organisationText())"
                             : "Sent \(issue.issuedAt.organisationText())")
                            .font(HSFont.meta)
                            .foregroundStyle(HS.slate)
                        if talk?.isCustomUpload == true {
                            HSBadge(text: "Custom uploaded talk", tone: .scheduled)
                        }
                    }
                    .hsCard()

                    if let purpose = talk?.purpose, !purpose.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(talk?.isCustomUpload == true ? "About this talk" : "Purpose")
                                .font(HSFont.sectionLabel)
                                .tracking(0.9)
                                .foregroundStyle(HS.slate2)
                            Text(purpose)
                                .font(HSFont.body)
                                .foregroundStyle(HS.ink)
                                .hsNoClip(8)
                        }
                        .hsCard()
                    }

                    if talk?.isCustomUpload != true, let points = talk?.keyPoints, !points.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Key control points")
                                .font(HSFont.sectionLabel)
                                .tracking(0.9)
                                .foregroundStyle(HS.slate2)
                            ForEach(Array(points.enumerated()), id: \.offset) { index, point in
                                HStack(alignment: .top, spacing: 8) {
                                    Text("\(index + 1).")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(HS.teal)
                                    Text(point)
                                        .font(HSFont.body)
                                        .foregroundStyle(HS.ink)
                                        .hsNoClip(4)
                                }
                            }
                        }
                        .hsCard()
                    }

                    Button {
                        HSHaptic.tap()
                        previewTalk()
                    } label: {
                        Label(
                            talk?.isCustomUpload == true ? "Preview / download original file" : (rams == nil ? "Preview / download talk" : "Preview RAMS"),
                            systemImage: "eye.fill"
                        )
                        .frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("hsSignTalk.previewDownloadOriginalFile")
                    .buttonStyle(HSGhostButton(tint: HS.blue))
                    .contextMenu {
                        if let reportTarget {
                            FileReportMenuButton(target: reportTarget, presented: $presentedReport)
                        }
                    }

                    Button {
                        HSHaptic.select()
                        readConfirmed.toggle()
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            Image(systemName: readConfirmed ? "checkmark.square.fill" : "square")
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundStyle(readConfirmed ? HS.teal : HS.slate2)
                            Text(rams == nil ? "I have read and understood this toolbox talk" : "I have read and understood this RAMS")
                                .font(HSFont.body)
                                .foregroundStyle(HS.ink)
                                .hsNoClip(3)
                            Spacer(minLength: 0)
                        }
                        .padding(14)
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(readConfirmed ? HS.teal : HS.line, lineWidth: readConfirmed ? 2 : 1)
                        )
                    }
                    .accessibilityIdentifier("hsSignTalk.checkmarkSquareFill")
                    .buttonStyle(.plain)
                    .hsCard(padding: 0)

                    HSSignaturePad(imageData: $signatureImageData)

                    if let offlineBlockedMessage {
                        Label(offlineBlockedMessage, systemImage: "wifi.slash")
                            .font(HSFont.meta)
                            .foregroundStyle(.orange)
                            .hsNoClip(3)
                            .accessibilityIdentifier("hsSignTalk.offlineBlocked")
                    } else if !canSubmit {
                        Text(submitHint)
                            .font(HSFont.meta)
                            .foregroundStyle(HS.slate2)
                            .hsNoClip(2)
                    }

                    Button {
                        guard let signatureImageData else { return }
                        onSubmit(signatureImageData.base64EncodedString())
                        dismiss()
                    } label: {
                        Label("Submit signature", systemImage: "checkmark.seal.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("hsSignTalk.submitSignature")
                    .buttonStyle(HSFilledButton(tone: .teal))
                    .disabled(!canSubmit)
                    .opacity(canSubmit ? 1 : 0.45)
                }
                .padding(16)
            }
            .hsScreen()
            .navigationTitle("Sign Toolbox Talk")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .foregroundStyle(.white)
                        .accessibilityIdentifier("hsSignTalk.cancel")
                }
            }
            .sheet(item: $documentPreview) { item in
                InAppRemoteDocumentViewer(source: item.source, title: item.title, noun: item.noun)
            }
            .sheet(item: $shareURL) { item in
                HSDocumentActivityView(activityItems: [item.url])
            }
            .fileReportSheet($presentedReport)
        }
    }

    private var submitHint: String {
        if !readConfirmed && signatureImageData == nil {
            return "Confirm you have read the talk and add your signature to submit."
        }
        if !readConfirmed { return "Tick the declaration before submitting." }
        return "Add your signature before submitting."
    }

    private func previewTalk() {
        if let rams, let remote = rams.storedFileURL {
            documentPreview = HSDocumentPreviewItem(title: rams.title, remoteURL: remote, noun: "RAMS")
            return
        }
        if let talk, talk.isCustomUpload, let remote = talk.storedFileURL {
            documentPreview = HSDocumentPreviewItem(title: talk.displayTitle, remoteURL: remote, noun: "toolbox talk")
            return
        }
        if let talk, let generated = HSTalkPDFBuilder.makePDF(for: talk) {
            documentPreview = HSDocumentPreviewItem(title: talk.displayTitle, localURL: generated, noun: "toolbox talk")
        }
    }
}

private struct HSSignedTalkView: View {
    let issue: HSToolboxIssue
    let talk: HSToolboxTalk?
    var rams: HSRamsDocument? = nil
    let signature: HSToolboxSignature?
    /// Signed on this device while offline; the server does not have it yet.
    var isPendingSync: Bool = false
    @EnvironmentObject var userStore: UserStore

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(talk?.title ?? rams?.title ?? "Sign-off")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(HS.ink)
                    Text("W/C \(issue.weekCommencing.organisationText())")
                        .font(.system(size: 12))
                        .foregroundStyle(HS.slate)
                    HSStatusBadge(text: isPendingSync ? ProjectHealthSafetyViewModel.pendingSyncLabel : "Signed",
                                  tone: isPendingSync ? .warn : .ok)
                    if let purpose = talk?.purpose, !purpose.isEmpty {
                        Text(purpose)
                            .font(.system(size: 13))
                            .foregroundStyle(HS.slate)
                    }
                    if let signatureBase64 = signature?.signatureImageBase64,
                       let data = Data(base64Encoded: signatureBase64),
                       let image = UIImage(data: data) {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity)
                            .frame(height: 170)
                            .background(HS.bgDeep)
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(HS.line, lineWidth: 1)
                            )
                    }
                    if let signedAt = signature?.signedAt {
                        let signer = userStore.organizationUsers.first(where: { $0.id == signature?.userId })
                        let signerName = signer?.fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? signer?.fullName : signer?.email
                        Text("Signed by \(signerName ?? "User") at \(HSTalkSignatureTimestamp.dateLine(signedAt)) \(HSTalkSignatureTimestamp.timeLine(signedAt))")
                            .font(.system(size: 11))
                            .foregroundStyle(HS.slate2)
                    }
                }
                .hsCard()
                .padding(16)
            }
            .background(HS.bg.ignoresSafeArea())
            .navigationTitle("Signed Talk")
            .navigationBarTitleDisplayMode(.inline)
            .ppNavyNavigationBar()
        }
    }
}

private struct HSUploadTalkSheet: View {
    let onSave: (String, String, String, [String], URL?, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var trade = "General"
    @State private var purpose = ""
    @State private var showFileImporter = false
    @State private var selectedFileURL: URL?
    @State private var selectedFileName: String?
    private let trades = ["General"] + StaffTradeType.pickerCases.map(\.rawValue)

    private var canSave: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !trade.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && selectedFileURL != nil
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Upload Toolbox Talk")
                        .font(HSFont.heroTitle)
                        .foregroundStyle(HS.ink)
                        .hsNoClip(2)
                    Text("The PDF you upload is the talk that gets issued, previewed, downloaded and signed against.")
                        .font(HSFont.body)
                        .foregroundStyle(HS.slate)
                        .hsNoClip(4)

                    HSUploadDropZone(
                        title: selectedFileName ?? "Upload talk (PDF)",
                        subtitle: selectedFileName == nil ? "PDF required — this is the file people will sign against" : "Ready to save",
                        isFilled: selectedFileName != nil
                    ) { showFileImporter = true }

                    VStack(alignment: .leading, spacing: 12) {
                        Text("Please fill this in when uploading your TBT.")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(HS.ink)
                            .hsNoClip(3)
                        HSFormField(label: "Talk title", text: $title, placeholder: "e.g. Site-specific working rules")
                        HSFormMenuField(label: "Trade", value: trade) {
                            ForEach(trades, id: \.self) { t in
                                Button(t) { trade = t }
                                    .accessibilityIdentifier("hsUploadTalk.row.\(t).\(AccessibilityID.token(t))")
                            }
                        }
                        HSFormMultilineField(label: "Small description about the talk", text: $purpose, placeholder: "What this talk is about")
                    }
                    .hsCard()

                    if !canSave {
                        Text("Add the PDF, talk title, trade and a short description to enable Save.")
                            .font(HSFont.meta)
                            .foregroundStyle(HS.slate2)
                            .hsNoClip(3)
                    }

                    Button {
                        guard canSave else { return }
                        onSave(
                            title.trimmingCharacters(in: .whitespacesAndNewlines),
                            trade.trimmingCharacters(in: .whitespacesAndNewlines),
                            purpose.trimmingCharacters(in: .whitespacesAndNewlines),
                            [],
                            selectedFileURL,
                            selectedFileName
                        )
                        dismiss()
                    } label: {
                        Label("Save to library", systemImage: "checkmark")
                            .frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("hsUploadTalk.saveToLibrary")
                    .buttonStyle(HSFilledButton(tone: .teal))
                    .disabled(!canSave)
                    .opacity(canSave ? 1 : 0.45)
                }
                .padding(16)
            }
            .hsScreen()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .accessibilityIdentifier("hsUploadTalk.cancel")
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.pdf],
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    if let persisted = HSImportedFile.persist(url) {
                        selectedFileURL = persisted.url
                        selectedFileName = persisted.name
                    } else {
                        selectedFileURL = url
                        selectedFileName = url.lastPathComponent
                    }
                }
            }
        }
    }
}

private struct HSRamsUploadSheet: View {
    let onSave: (String, String?, Date?, [String], URL?, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var docTitle = ""
    @State private var trade: String = ""
    @State private var reviewDate = Date()
    @State private var selectedFileURL: URL?
    @State private var selectedFileName: String?
    @State private var showFileImporter = false
    private let trades = [""] + ["General"] + StaffTradeType.pickerCases.map(\.rawValue)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Upload RAMS")
                        .font(HSFont.heroTitle)
                        .foregroundStyle(HS.ink)
                        .hsNoClip(2)
                    Text("Upload a Risk Assessment & Method Statement. Operatives can view it and managers can share with clients.")
                        .font(HSFont.body)
                        .foregroundStyle(HS.slate)
                        .hsNoClip(4)

                    HSUploadDropZone(
                        title: selectedFileName ?? "Upload RAMS document",
                        subtitle: selectedFileName == nil ? "PDF or photo up to 10 MB" : "Ready to publish",
                        isFilled: selectedFileName != nil
                    ) { showFileImporter = true }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Details")
                            .font(HSFont.sectionLabel)
                            .tracking(0.9)
                            .foregroundStyle(HS.slate2)
                        HSFormField(label: "Document title", text: $docTitle, placeholder: "e.g. CAT A Fit-Out — Master RAMS")
                        HSFormMenuField(label: "Trade / area", value: trade.isEmpty ? "Select trade (optional)" : trade) {
                            ForEach(trades, id: \.self) { t in
                                Button(t.isEmpty ? "Unassigned" : t) { trade = t }
                                    .accessibilityIdentifier("hsRamsUpload.row.\(t).unassigned")
                            }
                        }
                        DatePicker("Review date", selection: $reviewDate, displayedComponents: .date)
                            .closesCalendarOnDayPick(reviewDate)
                            .environment(\.calendar, OrganizationRulebookContext.calendar)
                            .environment(\.timeZone, OrganizationRulebookContext.timeZone)
                            .accessibilityIdentifier("hsRamsUpload.reviewDate")
                            .datePickerStyle(.compact)
                            .font(.system(size: 14, weight: .medium))
                    }
                    .hsCard()

                    Button {
                        let cleanTrade = trade.trimmingCharacters(in: .whitespacesAndNewlines)
                        onSave(
                            docTitle.trimmingCharacters(in: .whitespacesAndNewlines),
                            cleanTrade.isEmpty ? nil : cleanTrade,
                            reviewDate,
                            [],
                            selectedFileURL,
                            selectedFileName
                        )
                        dismiss()
                    } label: {
                        Label("Publish RAMS", systemImage: "checkmark")
                            .frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("hsRamsUpload.publishRAMS")
                    .buttonStyle(HSFilledButton(tone: .blue))
                    .disabled(docTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .opacity(docTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1)
                }
                .padding(16)
            }
            .hsScreen()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }
                .accessibilityIdentifier("hsRamsUpload.cancel") } }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: StorageUploadPolicy.workFileContentTypes,
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    if let persisted = HSImportedFile.persist(url) {
                        selectedFileURL = persisted.url
                        selectedFileName = persisted.name
                    } else {
                        selectedFileURL = url
                        selectedFileName = url.lastPathComponent
                    }
                }
            }
        }
    }
}

private struct HSOtherDocumentUploadSheet: View {
    let onSave: (String, String?, String?, Bool, URL?, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var docTitle = ""
    @State private var trade = ""
    @State private var category = "trade"
    @State private var issuableToClient = true
    @State private var selectedFileURL: URL?
    @State private var selectedFileName: String?
    @State private var showFileImporter = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Add H&S Document")
                        .font(HSFont.heroTitle)
                        .foregroundStyle(HS.ink)
                        .hsNoClip(2)
                    Text("Add a Safe Isolation procedure, COSHH sheet, permit, or site-wide H&S document.")
                        .font(HSFont.body)
                        .foregroundStyle(HS.slate)
                        .hsNoClip(4)

                    HSUploadDropZone(
                        title: selectedFileName ?? "Upload document",
                        subtitle: selectedFileName == nil ? "PDF or photo up to 10 MB" : "Ready to save",
                        isFilled: selectedFileName != nil
                    ) { showFileImporter = true }

                    VStack(alignment: .leading, spacing: 8) {
                        HSFormField(label: "Document title", text: $docTitle, placeholder: "e.g. Safe Isolation Procedure")
                        HSFormField(label: "Trade", text: $trade, placeholder: "Optional")
                        HSFormMenuField(label: "Category", value: category) {
                            Button("trade") { category = "trade" }
                                .accessibilityIdentifier("hsOtherDocumentUpload.trade")
                            Button("site_wide") { category = "site_wide" }
                                .accessibilityIdentifier("hsOtherDocumentUpload.siteWide")
                        }
                        Toggle("Issuable to client", isOn: $issuableToClient)
                            .accessibilityIdentifier("hsOtherDocumentUpload.issuableToClient")
                    }
                    .hsCard()

                    Button {
                        let cleanTrade = trade.trimmingCharacters(in: .whitespacesAndNewlines)
                        let cleanCategory = category.trimmingCharacters(in: .whitespacesAndNewlines)
                        onSave(
                            docTitle.trimmingCharacters(in: .whitespacesAndNewlines),
                            cleanTrade.isEmpty ? nil : cleanTrade,
                            cleanCategory.isEmpty ? nil : cleanCategory,
                            issuableToClient,
                            selectedFileURL,
                            selectedFileName
                        )
                        dismiss()
                    } label: {
                        Label("Save document", systemImage: "checkmark")
                            .frame(maxWidth: .infinity)
                    }
                    .accessibilityIdentifier("hsOtherDocumentUpload.saveDocument")
                    .buttonStyle(HSFilledButton(tone: .blue))
                    .disabled(docTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .opacity(docTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.45 : 1)
                }
                .padding(16)
            }
            .hsScreen()
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }
                .accessibilityIdentifier("hsOtherDocumentUpload.cancel") } }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: StorageUploadPolicy.workFileContentTypes,
                allowsMultipleSelection: false
            ) { result in
                if case .success(let urls) = result, let url = urls.first {
                    if let persisted = HSImportedFile.persist(url) {
                        selectedFileURL = persisted.url
                        selectedFileName = persisted.name
                    } else {
                        selectedFileURL = url
                        selectedFileName = url.lastPathComponent
                    }
                }
            }
        }
    }
}

private struct HSUploadDropZone: View {
    let title: String
    let subtitle: String
    let isFilled: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 10) {
                Image(systemName: isFilled ? "checkmark.circle.fill" : "arrow.up.doc.fill")
                    .font(.system(size: 28, weight: .semibold))
                    .foregroundStyle(isFilled ? HS.green : HS.blue)
                    .frame(width: 56, height: 56)
                    .background((isFilled ? HS.green.opacity(0.15) : HS.blue.opacity(0.12)))
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(HS.ink)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(HS.slate)
            }
            .frame(maxWidth: .infinity)
            .padding(22)
            .background(HS.card)
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(style: StrokeStyle(lineWidth: 2, dash: [6]))
                    .foregroundStyle(isFilled ? HS.green.opacity(0.6) : HS.blue.opacity(0.4))
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .accessibilityIdentifier("hsUploadDropZone.\(AccessibilityID.token(title))")
        .buttonStyle(.plain)
    }
}

private struct HSFormField: View {
    let label: String
    @Binding var text: String
    let placeholder: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HS.slate2)
                .textCase(.uppercase)
            TextField(placeholder, text: $text)
                .accessibilityIdentifier("hsFormField.\(AccessibilityID.token(placeholder))")
                .font(.system(size: 15, weight: .medium))
                .textInputAutocapitalization(.sentences)
        }
    }
}

private struct HSFormMultilineField: View {
    let label: String
    @Binding var text: String
    let placeholder: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(HS.slate2)
                .textCase(.uppercase)
            TextField(placeholder, text: $text, axis: .vertical)
                .accessibilityIdentifier("hsFormMultilineField.\(AccessibilityID.token(placeholder))")
                .lineLimit(4...8)
                .font(.system(size: 15, weight: .medium))
        }
    }
}

private struct HSFormMenuField<MenuContent: View>: View {
    let label: String
    let value: String
    @ViewBuilder let menuContent: () -> MenuContent

    var body: some View {
        Menu {
            menuContent()
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(HS.slate2)
                    .textCase(.uppercase)
                HStack {
                    Text(value)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(value.contains("Select") ? HS.slate2 : HS.ink)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(HS.slate2)
                }
            }
        }
            .accessibilityIdentifier("hsFormMenuField.select")
    }
}

private enum HSTalkPDFBuilder {
    static func makePDF(for talk: HSToolboxTalk) -> URL? {
        makeStyledPDF(talk: talk, issue: nil, signatures: [], userLookup: [])
    }

    static func makeStyledPDF(
        talk: HSToolboxTalk,
        issue: HSToolboxIssue?,
        signatures: [HSToolboxSignature],
        userLookup: [AppUser]
    ) -> URL? {
        let safeName = talk.displayTitle.replacingOccurrences(of: " ", with: "_")
        let fileName = "ToolboxTalk-\(safeName)-\(Int(Date().timeIntervalSince1970)).pdf"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        let pageRect = CGRect(x: 0, y: 0, width: 595, height: 842)
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)
        let orgBadge = HSDocumentOrgBadge.currentDisplay

        let navy = UIColor(red: 0.055, green: 0.122, blue: 0.2, alpha: 1)
        let cyan = UIColor(red: 0.169, green: 0.733, blue: 0.937, alpha: 1)
        let amber = UIColor(red: 0.902, green: 0.624, blue: 0.161, alpha: 1)
        let ink = UIColor(red: 0.086, green: 0.125, blue: 0.18, alpha: 1)
        let slate = UIColor(red: 0.357, green: 0.42, blue: 0.5, alpha: 1)
        let line = UIColor(red: 0.902, green: 0.933, blue: 0.961, alpha: 1)

        func drawPill(_ text: String, x: CGFloat, y: CGFloat, fill: UIColor, textColor: UIColor) -> CGFloat {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 10.5, weight: .bold),
                .foregroundColor: textColor
            ]
            let w = (text as NSString).size(withAttributes: attrs).width + 20
            let h: CGFloat = 18
            fill.setFill()
            UIBezierPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerRadius: 7).fill()
            (text as NSString).draw(at: CGPoint(x: x + 10, y: y + 4), withAttributes: attrs)
            return w
        }

        do {
            try renderer.writePDF(to: url) { pdf in
                pdf.beginPage()

                // Header band
                let bandRect = CGRect(x: 0, y: 0, width: pageRect.width, height: 92)
                navy.setFill()
                UIRectFill(bandRect)
                amber.setFill()
                UIRectFill(CGRect(x: 0, y: 92, width: pageRect.width, height: 4))
                ("PROJECT " as NSString).draw(at: CGPoint(x: 26, y: 28), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 13, weight: .bold),
                    .foregroundColor: UIColor.white
                ])
                ("PLANNER" as NSString).draw(at: CGPoint(x: 88, y: 28), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 13, weight: .bold),
                    .foregroundColor: cyan
                ])
                drawOrganizationDocumentBadgePDF(text: orgBadge, in: CGRect(x: 168, y: 24, width: 50, height: 36))
                ("TOOLBOX TALK" as NSString).draw(at: CGPoint(x: 26, y: 48), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 11, weight: .medium),
                    .foregroundColor: UIColor(red: 0.62, green: 0.70, blue: 0.81, alpha: 1)
                ])
                ("REF" as NSString).draw(at: CGPoint(x: pageRect.width - 126, y: 24), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 10, weight: .bold),
                    .foregroundColor: UIColor(red: 0.5, green: 0.6, blue: 0.72, alpha: 1)
                ])
                (talk.id as NSString).draw(at: CGPoint(x: pageRect.width - 126, y: 40), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 18, weight: .bold),
                    .foregroundColor: UIColor.white
                ])

                // Body
                let margin: CGFloat = 26
                var y: CGFloat = 114
                (talk.displayTitle as NSString).draw(at: CGPoint(x: margin, y: y), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 26, weight: .bold),
                    .foregroundColor: ink
                ])
                y += 40

                let tradeLine = talk.isGeneral ? "General H&S" : talk.trades.joined(separator: ", ")
                var x = margin
                x += drawPill(talk.id, x: x, y: y, fill: UIColor(red: 0.91, green: 0.94, blue: 1, alpha: 1), textColor: UIColor(red: 0.145, green: 0.388, blue: 0.922, alpha: 1)) + 8
                x += drawPill(tradeLine, x: x, y: y, fill: UIColor(red: 0.933, green: 0.953, blue: 0.976, alpha: 1), textColor: slate) + 8
                x += drawPill("v\(talk.version)", x: x, y: y, fill: UIColor(red: 0.933, green: 0.953, blue: 0.976, alpha: 1), textColor: slate) + 8
                _ = drawPill(talk.status.rawValue.capitalized, x: x, y: y, fill: UIColor(red: 0.894, green: 0.969, blue: 0.933, alpha: 1), textColor: UIColor(red: 0.102, green: 0.647, blue: 0.392, alpha: 1))
                y += 34

                // Info cards
                let cardW = (pageRect.width - margin * 2 - 24) / 3
                let info: [(String, String)] = [
                    ("Project", issue?.projectId.uuidString.prefix(8).uppercased() ?? "Library talk"),
                    ("Week commencing", issue.map { "W/C " + $0.weekCommencing.organisationText() } ?? "W/C —"),
                    ("Presented by", "Project Planner")
                ]
                for idx in 0..<3 {
                    let r = CGRect(x: margin + CGFloat(idx) * (cardW + 12), y: y, width: cardW, height: 58)
                    UIColor(red: 0.965, green: 0.976, blue: 0.988, alpha: 1).setFill()
                    UIBezierPath(roundedRect: r, cornerRadius: 10).fill()
                    line.setStroke()
                    UIBezierPath(roundedRect: r, cornerRadius: 10).stroke()
                    (info[idx].0.uppercased() as NSString).draw(at: CGPoint(x: r.minX + 10, y: r.minY + 8), withAttributes: [
                        .font: UIFont.systemFont(ofSize: 9.5, weight: .bold),
                        .foregroundColor: UIColor(red: 0.604, green: 0.651, blue: 0.706, alpha: 1)
                    ])
                    (String(info[idx].1) as NSString).draw(at: CGPoint(x: r.minX + 10, y: r.minY + 25), withAttributes: [
                        .font: UIFont.systemFont(ofSize: 12.5, weight: .semibold),
                        .foregroundColor: ink
                    ])
                }
                y += 74

                func sectionTitle(_ title: String) {
                    (title.uppercased() as NSString).draw(at: CGPoint(x: margin, y: y), withAttributes: [
                        .font: UIFont.systemFont(ofSize: 11, weight: .bold),
                        .foregroundColor: cyan
                    ])
                    y += 16
                    line.setFill()
                    UIRectFill(CGRect(x: margin, y: y, width: pageRect.width - margin * 2, height: 2))
                    y += 8
                }

                sectionTitle("Purpose")
                let purposeRect = CGRect(x: margin, y: y, width: pageRect.width - margin * 2, height: 48)
                (talk.purpose as NSString).draw(with: purposeRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [
                    .font: UIFont.systemFont(ofSize: 13.5, weight: .regular),
                    .foregroundColor: UIColor(red: 0.184, green: 0.243, blue: 0.314, alpha: 1)
                ], context: nil)
                y += 60

                sectionTitle("Key control points")
                for point in talk.keyPoints {
                    cyan.setFill()
                    UIBezierPath(ovalIn: CGRect(x: margin + 4, y: y + 6, width: 8, height: 8)).fill()
                    let pointRect = CGRect(x: margin + 18, y: y, width: pageRect.width - margin * 2 - 20, height: 34)
                    (point as NSString).draw(with: pointRect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [
                        .font: UIFont.systemFont(ofSize: 12.5, weight: .regular),
                        .foregroundColor: UIColor(red: 0.184, green: 0.243, blue: 0.314, alpha: 1)
                    ], context: nil)
                    y += 20
                }
                y += 8

                sectionTitle("References")
                let refBox = CGRect(x: margin, y: y, width: pageRect.width - margin * 2, height: 34)
                UIColor(red: 0.965, green: 0.976, blue: 0.988, alpha: 1).setFill()
                UIBezierPath(roundedRect: refBox, cornerRadius: 8).fill()
                amber.setFill()
                UIRectFill(CGRect(x: refBox.minX, y: refBox.minY, width: 3, height: refBox.height))
                ("Master RAMS · Relevant legislation · Permit to Work (where applicable)" as NSString).draw(in: CGRect(x: refBox.minX + 10, y: refBox.minY + 9, width: refBox.width - 14, height: 20), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 11.5, weight: .regular),
                    .foregroundColor: slate
                ])
                y += 46

                // Sign-off table
                ("ATTENDEE SIGN-OFF" as NSString).draw(at: CGPoint(x: margin, y: y), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 11, weight: .bold),
                    .foregroundColor: ink
                ])
                y += 18

                let tableX = margin
                let tableW = pageRect.width - margin * 2
                let rowH: CGFloat = 44
                // Wider date column + two-line timestamp so time is never clipped.
                let colW: [CGFloat] = [tableW * 0.24, tableW * 0.16, tableW * 0.32, tableW * 0.28]
                let headers = ["Name", "Trade", "Signature", "Date & time"]
                let footerReserve: CGFloat = 40

                func drawTableHeader(roundedTop: Bool) {
                    navy.setFill()
                    if roundedTop {
                        UIBezierPath(
                            roundedRect: CGRect(x: tableX, y: y, width: tableW, height: 32),
                            byRoundingCorners: [.topLeft, .topRight],
                            cornerRadii: CGSize(width: 8, height: 8)
                        ).fill()
                    } else {
                        UIRectFill(CGRect(x: tableX, y: y, width: tableW, height: 32))
                    }
                    var hx = tableX + 12
                    for i in 0..<headers.count {
                        (headers[i].uppercased() as NSString).draw(at: CGPoint(x: hx, y: y + 10), withAttributes: [
                            .font: UIFont.systemFont(ofSize: 9.5, weight: .bold),
                            .foregroundColor: UIColor.white
                        ])
                        hx += colW[i]
                    }
                    y += 32
                }

                drawTableHeader(roundedTop: true)

                let sorted = signatures.sorted { ($0.signedAt ?? .distantPast) > ($1.signedAt ?? .distantPast) }
                let rows = max(sorted.count, 2)
                for idx in 0..<rows {
                    if y + rowH > pageRect.height - footerReserve {
                        pdf.beginPage()
                        y = 32
                        drawTableHeader(roundedTop: false)
                    }
                    let rowRect = CGRect(x: tableX, y: y, width: tableW, height: rowH)
                    if idx % 2 == 1 {
                        UIColor(red: 0.98, green: 0.988, blue: 0.996, alpha: 1).setFill()
                        UIRectFill(rowRect)
                    }
                    line.setStroke()
                    UIBezierPath(rect: rowRect).stroke()
                    var cx = tableX
                    for w in colW.dropLast() {
                        cx += w
                        line.setFill()
                        UIRectFill(CGRect(x: cx, y: y, width: 1, height: rowH))
                    }

                    if idx < sorted.count {
                        let sig = sorted[idx]
                        let user = userLookup.first(where: { $0.id == sig.userId })
                        let name = (user?.fullName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? user?.fullName : user?.email) ?? sig.userId
                        let trade = user?.displayTradeType == "—" ? "" : (user?.displayTradeType ?? "")

                        (name as NSString).draw(in: CGRect(x: tableX + 12, y: y + 8, width: colW[0] - 14, height: 28), withAttributes: [
                            .font: UIFont.systemFont(ofSize: 11.5, weight: .semibold),
                            .foregroundColor: ink
                        ])
                        (trade as NSString).draw(in: CGRect(x: tableX + colW[0] + 12, y: y + 8, width: colW[1] - 14, height: 28), withAttributes: [
                            .font: UIFont.systemFont(ofSize: 11),
                            .foregroundColor: slate
                        ])

                        if sig.status == .signed,
                           let b64 = sig.signatureImageBase64,
                           let data = Data(base64Encoded: b64),
                           let img = UIImage(data: data) {
                            img.draw(in: CGRect(x: tableX + colW[0] + colW[1] + 12, y: y + 4, width: colW[2] - 24, height: rowH - 8))
                        } else {
                            UIColor(red: 0.79, green: 0.84, blue: 0.89, alpha: 1).setFill()
                            UIRectFill(CGRect(x: tableX + colW[0] + colW[1] + 12, y: y + rowH / 2, width: colW[2] - 24, height: 1))
                        }

                        let dateColor = sig.status == .signed ? slate : UIColor(red: 0.79, green: 0.635, blue: 0.29, alpha: 1)
                        HSTalkSignatureTimestamp.draw(
                            sig.status == .signed ? sig.signedAt : nil,
                            in: CGRect(x: tableX + colW[0] + colW[1] + colW[2] + 10, y: y + 6, width: colW[3] - 14, height: rowH - 10),
                            color: dateColor,
                            font: UIFont.systemFont(ofSize: 10.5, weight: .medium)
                        )
                    }
                    y += rowH
                }

                let signedCount = sorted.filter { $0.status == .signed }.count
                ("\(signedCount) of \(max(sorted.count, 1)) operatives signed." as NSString).draw(at: CGPoint(x: margin, y: y + 6), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 10.5, weight: .semibold),
                    .foregroundColor: slate
                ])

                // Footer
                let footerY = pageRect.height - 26
                line.setFill()
                UIRectFill(CGRect(x: margin, y: footerY - 8, width: pageRect.width - margin * 2, height: 1))
                ("Generated by Project Planner · \(talk.id) · v\(talk.version)" as NSString).draw(at: CGPoint(x: margin, y: footerY), withAttributes: [
                    .font: UIFont.systemFont(ofSize: 9.5, weight: .regular),
                    .foregroundColor: UIColor(red: 0.604, green: 0.651, blue: 0.706, alpha: 1)
                ])
            }
            return url
        } catch {
            return nil
        }
    }
}

private enum HSSignedTalkPDFBuilder {
    static func makePDF(
        talk: HSToolboxTalk,
        issue: HSToolboxIssue,
        signatures: [HSToolboxSignature],
        userLookup: [AppUser]
    ) async -> URL? {
        HSTalkPDFBuilder.makeStyledPDF(talk: talk, issue: issue, signatures: signatures, userLookup: userLookup)
    }
}

private struct HSSignaturePad: View {
    @Binding var imageData: Data?
    @State private var canvas = PKCanvasView()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("SIGNATURE")
                    .font(HSFont.sectionLabel)
                    .tracking(0.9)
                    .foregroundStyle(HS.slate2)
                Spacer()
                Button("Clear") {
                    canvas.drawing = PKDrawing()
                    imageData = nil
                }
                .accessibilityIdentifier("hsSignaturePad.clear")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(imageData == nil ? HS.slate2.opacity(0.5) : HS.red)
                .disabled(imageData == nil)
            }
            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(HS.bgDeep.opacity(0.6))
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                    .foregroundStyle(imageData == nil ? HS.slate2.opacity(0.45) : HS.teal.opacity(0.5))
                HSCanvasRepresentable(canvas: $canvas) { exportSignaturePNG() }
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                if imageData == nil {
                    VStack(spacing: 6) {
                        Image(systemName: "signature")
                            .font(.system(size: 22))
                            .foregroundStyle(HS.slate2.opacity(0.7))
                        Text("Sign with your finger")
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(HS.slate2)
                    }
                    .allowsHitTesting(false)
                }
                VStack {
                    Spacer()
                    Rectangle().fill(HS.slate2.opacity(0.25))
                        .frame(height: 1)
                        .padding(.horizontal, 22)
                        .padding(.bottom, 22)
                }
                .allowsHitTesting(false)
            }
            .frame(height: 170)
        }
        .hsCard()
    }

    private func exportSignaturePNG() {
        let bounds = canvas.drawing.bounds
        guard !bounds.isEmpty else {
            imageData = nil
            return
        }
        // One pixel per point: the image is stored twice in the job's one health & safety document (the `signatures`
        // array and `signatureRecords`), and Firestore refuses a document over 1 MiB, so a 3× image could fill it
        // after a handful of signatures, and every later signature then failed to save.
        imageData = canvas.drawing.image(from: bounds, scale: 1).pngData()
    }
}

private struct HSCanvasRepresentable: UIViewRepresentable {
    @Binding var canvas: PKCanvasView
    let onChange: () -> Void

    func makeUIView(context: Context) -> PKCanvasView {
        canvas.drawingPolicy = .anyInput
        canvas.tool = PKInkingTool(.pen, color: UIColor(red: 0.086, green: 0.125, blue: 0.18, alpha: 1), width: 3)
        canvas.delegate = context.coordinator
        canvas.backgroundColor = .clear
        return canvas
    }

    func updateUIView(_ uiView: PKCanvasView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onChange: onChange)
    }

    final class Coordinator: NSObject, PKCanvasViewDelegate {
        let onChange: () -> Void
        init(onChange: @escaping () -> Void) {
            self.onChange = onChange
        }
        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            onChange()
        }
    }
}

/// Light rounded sheet that slides up over the navy header (Home / Managers style). Visual only.
private struct HSSafetyContentSheet: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .background(PPColor.page)
            .clipShape(
                UnevenRoundedRectangle(
                    topLeadingRadius: PPMetrics.contentCornerRadius,
                    topTrailingRadius: PPMetrics.contentCornerRadius,
                    style: .continuous
                )
            )
            .padding(.top, -PPMetrics.contentOverlap)
    }
}
