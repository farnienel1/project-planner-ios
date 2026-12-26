//
//  ProjectTaskStore.swift
//  Project Planner
//
//  Created by Assistant on 26/11/2025.
//

import Foundation
import Combine
import FirebaseAuth
import FirebaseFirestore

@MainActor
class ProjectTaskStore: ObservableObject {
    @Published private(set) var tasks: [ProjectTask] = [] {
        didSet {
            JobAccessContext.updateOperativeJobIds(tasks: tasks)
            revision &+= 1
        }
    }
    /// Bumped on every change to `tasks`, so the Tasks screens memoise what they build from them (review of #305).
    private(set) var revision = 0
    @Published var isLoading = false
    /// RULEBOOK 1.91.0 §34 (review of #305): the organisation whose task list has a server answer (a load or a live
    /// server snapshot). Tasks screens show loading, never "No tasks", and keep remembered filters, until it has.
    @Published private(set) var finishedLoadOrganizationId: String?
    @Published var errorMessage: String?
    /// RULEBOOK 1.89.0 §34: the last task save or delete the server refused, shown to the person (before 1.89.0 it
    /// was only printed, so a refused delete or edit looked like it had worked until the next reload).
    @Published var lastWriteError: String?
    
    private var firebaseBackend: FirebaseBackend?
    private var cancellables = Set<AnyCancellable>()
    private var pendingReloadAfterCurrentLoad = false
    /// The open company's tasks this session has had from the server (read, heard live or saved).
    private var confirmedTaskIds: Set<UUID> = []
    
    func setFirebaseBackend(_ backend: FirebaseBackend) {
        self.firebaseBackend = backend
    }

    /// Live `tasks` for the organisation (one listener), read through `projectTask(documentId:data:)`
    /// (`parseTaskDocument`). A server snapshot replaces the list, except tasks this device still has queued
    /// in the outbox ("Pending sync", RULEBOOK §2) and its own new tasks the server has not confirmed. Cached copy
    /// first; offline keeps the last copy.
    func startLiveUpdates(organizationId: String) {
        guard let firebaseBackend else { return }
        firebaseBackend.listenOrganizationQuery(
            key: "tasks",
            organizationId: organizationId,
            retryOnFailure: true,
            query: { $0.collection("tasks") }
        ) { [weak self] rows, fromCache in
            guard let self else { return }
            if !fromCache, self.finishedLoadOrganizationId != organizationId { self.finishedLoadOrganizationId = organizationId }
            let incoming = rows.compactMap { FirebaseBackend.projectTask(documentId: $0.id, data: $0.data) }
            self.applyLiveTasks(incoming, rowCount: LiveSnapshotMerge.readableRowCount(rows), fromCache: fromCache, organizationId: organizationId)
        }
    }

    /// The list after a live answer for `organizationId` (`incoming`, read from `rowCount` documents).
    func applyLiveTasks(_ incoming: [ProjectTask], rowCount: Int, fromCache: Bool, organizationId: String) {
        guard var next = LiveSnapshotMerge.apply(existing: tasks, incoming: incoming, fromCache: fromCache, rowCount: rowCount, collection: "tasks") else { return }
        if !fromCache {
            confirm(Set(incoming.map(\.id)), organizationId: organizationId)
            OfflineTaskLocalStore.shared.startTrackingUnconfirmedNewTasks(organizationId: organizationId)
        }
        let incomingIds = Set(next.map(\.id))
        let queued = tasks.filter {
            !incomingIds.contains($0.id) && OfflineOutboxStore.shared.hasPendingSync(entityId: $0.id.uuidString)
        }
        next = withUnconfirmedNewTasks(next + queued, organizationId: organizationId)
        guard next != tasks else { return }
        tasks = next
        OfflineTaskLocalStore.shared.save(next, organizationId: organizationId)
    }

    /// The server holds these tasks: from now on a save of one is an edit.
    private func confirm(_ ids: Set<UUID>, organizationId: String) {
        confirmedTaskIds.formUnion(ids)
        OfflineTaskLocalStore.shared.forgetUnconfirmedNewTasks(ids, organizationId: organizationId)
    }

    /// `list`, newest first, with this account's own new tasks that the server has not confirmed, and without another
    /// account's (the list kept on the phone is shared by everyone who signs in to this company here).
    private func withUnconfirmedNewTasks(_ list: [ProjectTask], organizationId: String) -> [ProjectTask] {
        let userId = firebaseBackend?.currentUser?.uid
        let waiting = OfflineTaskLocalStore.shared.unconfirmedNewTasks(organizationId: organizationId)
        let others = Set(waiting.filter { $0.createdByUserId != userId }.map(\.id))
        let shown = list.filter { !others.contains($0.id) }
        let ids = Set(shown.map(\.id))
        let own = waiting.filter { !ids.contains($0.id) && !others.contains($0.id) }
        return (shown + own).sorted { $0.createdAt > $1.createdAt }
    }

    func discardInMemoryForOrganizationSwitch() {
        tasks = []
        confirmedTaskIds = []
        isLoading = false
        finishedLoadOrganizationId = nil
        pendingReloadAfterCurrentLoad = false
        errorMessage = nil
    }

    func loadData() async {
        if isLoading {
            if firebaseBackend?.isBootstrappingOrgDataLoad == true {
                print("🔥🔥🔥 DEBUG: TaskStore loadData ignored (already loading during bootstrap); not queueing follow-up")
                return
            }
            pendingReloadAfterCurrentLoad = true
            print("🔥🔥🔥 DEBUG: TaskStore loadData ignored (already loading); queued one follow-up reload")
            return
        }

        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            print("🔥🔥🔥 DEBUG: TaskStore - Organization not set. firebaseBackend: \(firebaseBackend != nil), organization: \(firebaseBackend?.currentOrganization?.firestoreDocumentId ?? "nil")")
            errorMessage = "Organization not set"
            isLoading = false
            return
        }
        
        if tasks.isEmpty {
            let cached = withUnconfirmedNewTasks(OfflineTaskLocalStore.shared.load(organizationId: organizationId), organizationId: organizationId)
            if !cached.isEmpty {
                tasks = cached
            }
        }

        print("🔥🔥🔥 DEBUG: TaskStore - Loading tasks for organization: \(organizationId)")
        isLoading = true
        errorMessage = nil
        
        defer {
            isLoading = false
            if pendingReloadAfterCurrentLoad,
               self.firebaseBackend?.isBootstrappingOrgDataLoad != true {
                pendingReloadAfterCurrentLoad = false
                Task { @MainActor in
                    await self.loadData()
                }
            } else {
                pendingReloadAfterCurrentLoad = false
            }
        }

        do {
            let loadedTasks = try await firebaseBackend.loadProjectTasks(organizationId: organizationId)
            guard firebaseBackend.currentOrganization?.firestoreDocumentId == organizationId else { return }
            print("🔥🔥🔥 DEBUG: TaskStore - Loaded \(loadedTasks.count) tasks from Firebase")
            applyLoadedTasks(loadedTasks, keepsLocal: !firebaseBackend.suppressStaleOrganizationCache, organizationId: organizationId)
        } catch {
            print("🔥🔥🔥 DEBUG: TaskStore - Error loading tasks: \(error.localizedDescription)")
            let cached = withUnconfirmedNewTasks(OfflineTaskLocalStore.shared.load(organizationId: organizationId), organizationId: organizationId)
            if !cached.isEmpty {
                let cachedIds = Set(cached.map(\.id))
                let pendingLocal = tasks.filter { !cachedIds.contains($0.id) }
                tasks = withUnconfirmedNewTasks(cached + pendingLocal, organizationId: organizationId)
                errorMessage = nil
            } else if tasks.isEmpty {
                errorMessage = "Failed to load tasks: \(error.localizedDescription)"
            } else {
                errorMessage = nil
            }
        }
    }
    
    /// The list after a one-off load. `keepsLocal` false (a company switch) keeps only this company's unconfirmed new tasks.
    func applyLoadedTasks(_ loadedTasks: [ProjectTask], keepsLocal: Bool, organizationId: String) {
        // Keep tasks that were just created locally but are not yet visible on the server read (avoids “disappearing” tasks).
        let loadedIds = Set(loadedTasks.map(\.id))
        confirm(loadedIds, organizationId: organizationId)
        let pendingLocal = keepsLocal ? tasks.filter { !loadedIds.contains($0.id) } : []
        let waiting = Set(OfflineTaskLocalStore.shared.unconfirmedNewTasks(organizationId: organizationId).map(\.id))
        if pendingLocal.allSatisfy({ waiting.contains($0.id) }) {
            OfflineTaskLocalStore.shared.startTrackingUnconfirmedNewTasks(organizationId: organizationId)
        }
        tasks = withUnconfirmedNewTasks(loadedTasks + pendingLocal, organizationId: organizationId)
        OfflineTaskLocalStore.shared.save(tasks, organizationId: organizationId)
        finishedLoadOrganizationId = organizationId
    }

    func tasks(for projectId: UUID, includeCompleted: Bool = true) -> [ProjectTask] {
        tasks.filter { task in
            guard task.projectId == projectId else { return false }
            if includeCompleted {
                return true
            }
            return !task.isCompleted
        }
        .sorted { $0.createdAt > $1.createdAt }
    }
    
    /// Saves a new task. Throws when it was not saved, with the reason the form shows: the task then leaves this phone
    /// again, so what the form still holds is the only copy (owner, 26 Dec, point 1). A task whose save has no answer yet
    /// when the app closes stays, as before (`unconfirmedNewTasks`).
    func addTask(_ task: ProjectTask) async throws {
        // Check task limit (500 per project)
        let projectTaskCount = tasks(for: task.projectId, includeCompleted: true).count
        if projectTaskCount >= 500 {
            throw TaskLimitError.taskLimitReached
        }
        
        // RULEBOOK 1.10.0 §13: a new task stores who created it (`createdByUserId`, the signed-in account).
        var task = task
        if (task.createdByUserId ?? "").isEmpty { task.createdByUserId = firebaseBackend?.currentUser?.uid }
        if !tasks.contains(where: { $0.id == task.id }) { tasks.append(task) }
        let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId
        if let organizationId {
            OfflineTaskLocalStore.shared.addUnconfirmedNewTask(task, organizationId: organizationId)
            OfflineTaskLocalStore.shared.upsert(task, organizationId: organizationId)
        }
        guard await save(task, opened: nil) == nil else { return }
        tasks.removeAll { $0.id == task.id }
        if let organizationId {
            OfflineTaskLocalStore.shared.forgetUnconfirmedNewTasks([task.id], organizationId: organizationId)
            OfflineTaskLocalStore.shared.remove(taskId: task.id, organizationId: organizationId)
        }
        throw RecordEditRefusedError(message: lastWriteError
            ?? TaskRulebook.copy("errors", "saveFailed", fallback: "The task wasn't saved. Check your connection and try again."))
    }
    
    enum TaskLimitError: LocalizedError {
        case taskLimitReached
        
        var errorDescription: String? {
            switch self {
            case .taskLimitReached:
                return "Task limit reached. Please delete the first 50 completed tasks to clear some space."
            }
        }
    }
    
    func taskCount(for projectId: UUID) -> Int {
        tasks(for: projectId, includeCompleted: true).count
    }
    
    func completedTaskCount(for projectId: UUID) -> Int {
        tasks(for: projectId, includeCompleted: true).filter { $0.isCompleted }.count
    }
    
    /// Saves an edited task and says whether the server accepted it. On a refusal the row on screen goes back to the
    /// stored copy and `lastWriteError` says why. `opened` is the task as the person's screen opened it: only what they
    /// changed since is written (RULEBOOK 1.174.0 §34 `taskEditFields`). `listWaits`: the list shows the change only once
    /// it is saved. The complete step needs that: a task shown as completed at once leaves the list it was opened from,
    /// and takes the step, with its notes and photos, away before the server has answered.
    @discardableResult
    func updateTaskReportingError(_ task: ProjectTask, opened: ProjectTask, listWaits: Bool = false) async -> Bool {
        guard let index = tasks.firstIndex(where: { $0.id == task.id }) else {
            // The list no longer holds it: deleted on another device while this screen was open.
            let mode = (firebaseBackend?.currentOrganization?.firestoreDocumentId).map { saveMode(for: task.id, organizationId: $0) }
            lastWriteError = mode == .update
                ? RecordDeletedElsewhereError.message
                : TaskRulebook.copy("errors", "saveFailed", fallback: "The task wasn't saved. Check your connection and try again.")
            return false
        }
        let previous = tasks[index]
        if !listWaits {
            tasks[index] = task
            if let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId {
                OfflineTaskLocalStore.shared.upsert(task, organizationId: organizationId)
            }
        }
        let saved = await save(task, opened: opened)
        if listWaits, saved == nil { return false }
        // The task as it is stored now, not the copy this screen held: a colleague's photo or tick stays on the screen.
        if let back = tasks.firstIndex(where: { $0.id == task.id }) {
            let shown = saved ?? previous
            tasks[back] = shown
            if let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId {
                OfflineTaskLocalStore.shared.upsert(shown, organizationId: organizationId)
            }
        }
        return saved != nil
    }
    
    func deleteTask(_ task: ProjectTask) async {
        _ = await deleteTaskReportingError(task)
    }

    /// Deletes a task and says whether the server accepted it (RULEBOOK 1.89.0 §34: only admins delete; the security
    /// rules refuse anyone else). On a refusal the task comes back and `lastWriteError` says why.
    @discardableResult
    func deleteTaskReportingError(_ task: ProjectTask) async -> Bool {
        lastWriteError = nil
        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            lastWriteError = "Couldn't delete the task. Try again."
            return false
        }
        let original = tasks.first(where: { $0.id == task.id }) ?? task
        tasks.removeAll { $0.id == task.id }
        OfflineTaskLocalStore.shared.remove(taskId: task.id, organizationId: organizationId)
        // A new task that never reached the server is forgotten at once: offline the answer may not come before a refresh
        // or the app closing, and either would bring it back.
        let neverSaved = OfflineTaskLocalStore.shared.unconfirmedNewTasks(organizationId: organizationId).first { $0.id == task.id }
        OfflineTaskLocalStore.shared.forgetUnconfirmedNewTasks([task.id], organizationId: organizationId)

        do {
            try await firebaseBackend.deleteProjectTask(taskId: task.id, organizationId: organizationId)
            return true
        } catch {
            if let neverSaved { OfflineTaskLocalStore.shared.addUnconfirmedNewTask(neverSaved, organizationId: organizationId) }
            if !tasks.contains(where: { $0.id == original.id }) { tasks.append(original) }
            OfflineTaskLocalStore.shared.upsert(original, organizationId: organizationId)
            lastWriteError = Self.writeErrorText(error, deleting: true)
            return false
        }
    }

    /// How a save of `taskId` is written. Only a task the server is known to have held is an edit, refused when it is gone
    /// (deleted on another device). A new task whose first save is not confirmed is created, and so is a task from a list
    /// an older build kept, until the server has answered for it.
    func saveMode(for taskId: UUID, organizationId: String) -> RecordSaveMode {
        let local = OfflineTaskLocalStore.shared
        if local.unconfirmedNewTasks(organizationId: organizationId).contains(where: { $0.id == taskId }) { return .create }
        return confirmedTaskIds.contains(taskId) || local.tracksUnconfirmedNewTasks(organizationId: organizationId) ? .update : .create
    }

    /// The task as it is stored after the save, or nil when it was not saved (`lastWriteError` says why).
    @discardableResult
    private func save(_ task: ProjectTask, opened: ProjectTask?) async -> ProjectTask? {
        lastWriteError = nil
        guard let firebaseBackend = firebaseBackend,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId else {
            lastWriteError = "Couldn't save the task. Try again."
            return nil
        }

        do {
            let saved = try await firebaseBackend.saveProjectTask(
                task,
                opened: opened,
                organizationId: organizationId,
                mode: saveMode(for: task.id, organizationId: organizationId)
            )
            confirm([task.id], organizationId: organizationId)
            return saved.task
        } catch {
            lastWriteError = Self.writeErrorText(error, deleting: false)
            return nil
        }
    }

    /// The words a refused write shows (`TASK_COPY.errors`, the same words as web).
    static func writeErrorText(_ error: Error, deleting: Bool) -> String {
        let code = (error as NSError).code
        if let refused = error as? RecordEditRefusedError { return refused.message }
        // Deleted on another device, before the save or (FirestoreErrorCode.notFound == 5) while it was being written.
        if !deleting, error is RecordDeletedElsewhereError || ((error as NSError).domain == "FIRFirestoreErrorDomain" && code == 5) {
            return RecordDeletedElsewhereError.message
        }
        // FirestoreErrorCode.permissionDenied == 7
        if (error as NSError).domain == "FIRFirestoreErrorDomain", code == 7 {
            return deleting
                ? TaskRulebook.copy("errors", "deleteRefused", fallback: "Only an admin can delete a task.")
                : TaskRulebook.copy("errors", "noAccess", fallback: "You don't have access to this task.")
        }
        return deleting
            ? "Couldn't delete the task. Check your connection and try again."
            : TaskRulebook.copy("errors", "saveFailed", fallback: "The task wasn't saved. Check your connection and try again.")
    }
}





