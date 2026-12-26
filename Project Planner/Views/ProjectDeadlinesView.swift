import SwiftUI
import FirebaseFirestore
import Combine
import FirebaseAuth

struct ProjectDeadlinesView: View {
    let project: Project

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var userStore: UserStore
    @EnvironmentObject private var firebaseBackend: FirebaseBackend
    @EnvironmentObject private var bookingStore: BookingStore
    @EnvironmentObject private var operativeStore: OperativeStore
    @EnvironmentObject private var managerScheduleStore: ManagerScheduleStore
    @EnvironmentObject private var taskStore: ProjectTaskStore
    @EnvironmentObject private var notificationService: NotificationService
    @EnvironmentObject private var projectStore: ProjectStore
    @EnvironmentObject private var smartCache: SmartCacheService

    @StateObject private var store = DLStore(items: [])
    @State private var isLoading = true
    /// The list has been on screen: a reload never takes it, nor a form open on it, away again.
    @State private var wasShown = false
    @State private var errorMessage: String?
    @State private var siteAudits: [SiteAudit] = []
    /// The deadlines as last loaded from (or written to) the server: what the screen goes back to when a change is not
    /// saved.
    @State private var serverBaseItems: [DLDeadline] = []
    /// The stored row each copy on this screen was read from (`loadDeadlinesState` / a save), so a save can tell whether
    /// somebody changed the deadline since. Older copies are kept: a form may still be open on one.
    @State private var storedRows: [DLDeadline: RulebookJSONBox] = [:]
    /// This person's own changes on this screen, so that one is never taken for somebody else's.
    @State private var ownEdits = DeadlineOwnEdits()
    /// The files of refused presses that did upload: the next press takes the same one.
    @State private var uploadedFiles: [URL: (url: String, change: DLChange)] = [:]
    /// Saves run one after another, so two quick changes are both kept.
    @State private var persistTask: Task<Void, Never>?
    /// The reminder rows of saved deadlines, one save after another, never holding the next save.
    @State private var reminderRowsTask: Task<Void, Never>?

    /// RULEBOOK 1.166.0 §23 `canManageDeadlines`.
    private var canManage: Bool { userStore.canManageDeadlines() }
    private var contextKind: String { project.isSmallWorksDocument ? "Small Work" : "Project" }
    private var authorName: String { userStore.currentUser?.fullName ?? userStore.currentUser?.email ?? "Unknown" }
    private var projectNotificationName: String {
        let site = project.siteName.trimmingCharacters(in: .whitespacesAndNewlines)
        let job = project.jobNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        if site.isEmpty { return job }
        if job.isEmpty { return site }
        return "\(site) · \(job)"
    }

    var body: some View {
        Group {
            if isLoading && !wasShown && store.items.isEmpty {
                VStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        HSNavBar(title: "Deadlines",
                                 subtitle: "\(project.siteName) · \(project.jobNumber)",
                                 onBack: { dismiss() }) { EmptyView() }

                        DeadlinesLoadingNavyHeader(
                            contextName: project.siteName,
                            contextRef: project.jobNumber,
                            contextKind: contextKind
                        )
                    }
                    .padding(.bottom, PPMetrics.headerBottomPadding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .ppNavyHeader()

                    VStack(spacing: 0) {
                        Spacer()
                        ProgressView()
                        Spacer()
                    }
                    .modifier(DeadlinesLoadingContentSheet())
                }
                .background(PPColor.page.ignoresSafeArea())
            } else {
                DLDeadlinesScreen(
                    store: store,
                    contextName: project.siteName,
                    contextRef: project.jobNumber,
                    contextKind: contextKind,
                    // RULEBOOK §2: deadline changes are online only — the add and edit controls are off offline.
                    canManage: canManage && OfflinePolicy.isEnabled(.saveDeadlines, isOnline: smartCache.isOnline),
                    authorName: authorName,
                    people: people,
                    siteAudits: siteAudits.map { WorkAccess.siteAuditRef($0) },
                    tradeOptions: CanonicalBusinessEngine.deadlineFormTrades(nil),
                    onCommit: { deadline, opened, fileURL in
                        // In its own task: closing the form never stops the save.
                        let refusal = await Task { await commit(deadline, opened: opened, localFileURL: fileURL) }.value
                        guard Task.isCancelled else { return refusal }
                        // The form was closed while it was being saved, so this page says it.
                        store.unanswered[deadline.id] = nil
                        if let refusal { store.notSaved = refusal }
                        return nil
                    },
                    onBack: { dismiss() },
                    project: project,
                    jobSiteAudits: siteAudits
                )
                .onAppear { wasShown = true }
            }
        }
        .navigationBarHidden(true)
        .alert("Deadlines", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
                .accessibilityIdentifier("projectDeadlines.ok")
        } message: {
            Text(errorMessage ?? "")
        }
        .task(id: firebaseBackend.currentOrganization?.firestoreDocumentId ?? "") {
            let orgReady = organizationId() != nil
            guard orgReady else { return }
            store.bindPersistence { items, edit in
                await persistDeadlines(items, edit: edit)
            } syncNotifications: { items in
                await syncDeadlineAlerts(items)
            }
            await load()
        }
        .onReceive(NotificationCenter.default.publisher(for: .offlineSyncDidComplete)) { _ in
            Task { await load(preferRemote: true) }
        }
        .listensWhileOpen("deadlines", key: "deadlines", targetSuffix: project.documentId,
                          firebaseBackend: firebaseBackend,
                          query: { org in
                              let isSmallWorks = project.isSmallWorksDocument
                              let docId = CanonicalBusinessEngine.deadlinesDocumentId(projectId: project.documentId, isSmallWorks: isSmallWorks)
                                  ?? "deadlines_\(isSmallWorks ? "smallWorks" : "projects")_\(project.documentId.uppercased())"
                              return org.collection("settings").whereField(FieldPath.documentID(), in: [docId, "deadlineAssignments"])
                          }) {
            await load(preferRemote: true)
        }
        .onAppear {
            store.restrictToAssigneeUserId = canManage ? nil : userStore.currentUser?.id
            store.now = Date()
        }
    }

    private var people: [DLPerson] {
        WorkAccess.deadlinePeopleForJob(
            projectId: project.id,
            userStore: userStore,
            bookingStore: bookingStore,
            operativeStore: operativeStore,
            managerScheduleStore: managerScheduleStore,
            taskStore: taskStore
        )
    }

    /// AGENTS rule 2: the open organisation only, never the person's home company (`users/{uid}.organizationId`).
    private func organizationId() -> String? {
        FirebaseBackend.openOrganizationIdForWrites(
            requested: nil,
            openOrganizationId: firebaseBackend.currentOrganization?.firestoreDocumentId
        )
    }

    private func load(preferRemote: Bool = false) async {
        guard let orgId = organizationId() else {
            errorMessage = "Organization is unavailable."
            isLoading = false
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            if userStore.organizationUsers.isEmpty {
                await userStore.loadOrganizationUsers()
            }
            let local = OfflineDeadlineLocalStore.shared.load(projectId: project.id, organizationId: orgId)
            if !preferRemote, smartCache.isOnline == false, let local {
                store.replaceAll(local.items)
                store.lastKnownUpdatedAt = local.updatedAt
                serverBaseItems = local.items
            } else {
                let state = try await firebaseBackend.loadDeadlinesState(project: project, organizationId: orgId)
                if smartCache.isOnline == false, let local {
                    store.replaceAll(local.items)
                    store.lastKnownUpdatedAt = local.updatedAt ?? state.updatedAt
                    serverBaseItems = local.items
                } else {
                    store.replaceAll(state.items)
                    store.lastKnownUpdatedAt = state.updatedAt
                    serverBaseItems = state.items
                    ownEdits.readBack(state.items)
                    storedRows.merge(state.storedRows) { _, newest in newest }
                    OfflineDeadlineLocalStore.shared.save(
                        items: state.items,
                        projectId: project.id,
                        organizationId: orgId,
                        updatedAt: state.updatedAt
                    )
                }
            }
            store.restrictToAssigneeUserId = canManage ? nil : userStore.currentUser?.id
            store.now = Date()
            if smartCache.isOnline {
                siteAudits = (try? await firebaseBackend.loadSiteAudits(organizationId: orgId, projectId: project.id)) ?? siteAudits
            }
            await syncDeadlineAlerts(store.items)
            await notificationService.syncDeadlineInboxNotifications(items: store.items, projectName: projectNotificationName)
        } catch {
            if let local = OfflineDeadlineLocalStore.shared.load(projectId: project.id, organizationId: orgId) {
                store.replaceAll(local.items)
                store.lastKnownUpdatedAt = local.updatedAt
                serverBaseItems = local.items
                store.restrictToAssigneeUserId = canManage ? nil : userStore.currentUser?.id
            } else {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// RULEBOOK §2: deadlines are not in `OFFLINE_ACTIONS`, so a change is online only — offline it is put back and
    /// the person is told; nothing is queued. Online, only this one change is laid over the stored list
    /// (`saveDeadlineChanges`); a deadline someone else changed meanwhile is not overwritten, and the person is told
    /// that theirs was not saved. `items` is the list on screen with the change made.
    private func persistDeadlines(_ items: [DLDeadline], edit: DLDeadlineEdit) async {
        ownEdits.made(edit)
        let previous = persistTask
        let task = Task { @MainActor in
            await previous?.value
            let refusal = await saveDeadlineChanges(items, edit: edit)
            // Point 33: the form that is open on this change shows why itself; any other change is told here.
            if let answered = edit.answered {
                answered(refusal)
            } else if let refusal {
                store.notSaved = refusal
            }
        }
        persistTask = task
        await task.value
    }

    private func openedCopies(of edit: DLDeadlineEdit) -> [FirebaseBackend.DeadlineOpenedCopy] {
        let earlier = edit.answered == nil ? [] : store.unanswered[edit.to.id] ?? []
        return DeadlineOwnEdits.withUnanswered(earlier, opened: ownEdits.opened(by: edit), next: edit.to).map { copy in
            FirebaseBackend.DeadlineOpenedCopy(item: copy, storedRow: copy.flatMap { storedRows[$0] })
        }
    }

    /// Why it was not saved; nil when it was.
    private func saveDeadlineChanges(_ items: [DLDeadline], edit: DLDeadlineEdit) async -> String? {
        guard let orgId = organizationId() else {
            ownEdits.notSaved(edit)
            return "Cannot save without organization."
        }
        guard OfflinePolicy.isEnabled(.saveDeadlines, isOnline: smartCache.isOnline) else {
            ownEdits.notSaved(edit)
            store.replaceAll(DeadlineScreenMerge.screenAfterSave(sent: items, saved: serverBaseItems, onScreen: store.items))
            Feedback.saved(false)
            return OnlineOnlyActionError(actionId: OfflineAction.saveDeadlines.rawValue).localizedDescription
        }
        let answer = DeadlineSaveAnswer()
        do {
            let opened = openedCopies(of: edit)
            let baseUpdatedAt = store.lastKnownUpdatedAt
            // Bounded, so neither a form nor the next change waits for ever on a dead link.
            let result = try await answer.wait(late: { result in
                followUp(edit, saved: result.items.first { $0.id == edit.to.id }, organizationId: orgId)
            }) { stored in
                _ = try await firebaseBackend.saveDeadlineChanges(
                    opened: opened,
                    next: [edit.to],
                    projectId: project.id,
                    projectKey: project.documentId,
                    isSmallWorks: project.isSmallWorksDocument,
                    organizationId: orgId,
                    baseUpdatedAt: baseUpdatedAt,
                    onStored: stored
                )
            }
            // The list as stored, read back through the rulebook reader.
            serverBaseItems = result.items
            ownEdits.readBack(result.items)
            storedRows.merge(result.storedRows) { _, newest in newest }
            if result.message == nil {
                let saved = result.items.first { $0.id == edit.to.id }
                ownEdits.saved(edit, as: saved)
                store.unanswered[edit.to.id] = nil
                followUp(edit, saved: saved, organizationId: orgId)
            } else {
                ownEdits.notSaved(edit)
            }
            store.lastKnownUpdatedAt = Date()
            // Review of #242: only the deadlines the person has not changed since this save was sent take the saved
            // copy; a newer edit still waiting to be saved stays on screen.
            let screen = DeadlineScreenMerge.screenAfterSave(sent: items, saved: result.items, onScreen: store.items)
            if screen != store.items {
                store.replaceAll(screen)
            }
            OfflineDeadlineLocalStore.shared.save(
                items: result.items,
                projectId: project.id,
                organizationId: orgId,
                updatedAt: store.lastKnownUpdatedAt
            )
            Feedback.saved(result.message == nil)
            return result.message
        } catch {
            ownEdits.notSaved(edit)
            if edit.answered != nil { store.unanswered[edit.to.id, default: []].insert(edit.to, at: 0) }
            // Puts back only what this save sent; a newer edit made since stays (its own save follows).
            store.replaceAll(DeadlineScreenMerge.screenAfterSave(sent: items, saved: serverBaseItems, onScreen: store.items))
            Feedback.saved(false)
            return error.localizedDescription
        }
    }

    /// What follows a save the server accepted, also one that it answered late: the reminder rows, and new people are told.
    /// In tasks of its own: these writes have no time limit, so neither the form nor the next change waits for them.
    private func followUp(_ edit: DLDeadlineEdit, saved: DLDeadline?, organizationId orgId: String) {
        writeReminderRows(previous: edit.from, saved: saved ?? edit.to, organizationId: orgId)
        Task {
            // Another company opened since: its inbox is not this deadline's.
            guard organizationId() == orgId else { return }
            await notifyNewAssignees(previous: edit.from, current: edit.to)
        }
    }

    /// Saves what the form sends. The answer is why it was not saved, for the form to show and stay open on; nil once it
    /// is saved.
    private func commit(_ draft: DLDeadline, opened: DLDeadline?, localFileURL: URL?) async -> String? {
        guard let orgId = organizationId() else {
            Feedback.saved(false)
            return "Cannot save without organization."
        }
        // RULEBOOK §2: deadlines are online only (not in `OFFLINE_ACTIONS`); nothing is saved on the device.
        guard OfflinePolicy.isEnabled(.saveDeadlines, isOnline: smartCache.isOnline) else {
            Feedback.saved(false)
            return OnlineOnlyActionError(actionId: OfflineAction.saveDeadlines.rawValue).localizedDescription
        }
        var item = draft
        item.projectId = project.id
        item.contextKind = contextKind
        if item.createdByUserId.isEmpty {
            item.createdByUserId = userStore.currentUser?.id ?? firebaseBackend.currentUser?.uid ?? ""
        }
        if let localFileURL, let uploaded = uploadedFiles[localFileURL] {
            item.fileURL = uploaded.url
            item.fileName = item.fileName ?? localFileURL.lastPathComponent
            item.history.insert(uploaded.change, at: 0)
        } else if let localFileURL {
            do {
                let name = item.fileName ?? localFileURL.lastPathComponent
                let url = try await firebaseBackend.uploadHealthSafetyFile(
                    localFileURL,
                    organizationId: orgId,
                    projectId: project.id,
                    category: "deadlines",
                    fileName: name
                )
                item.fileURL = url
                item.fileName = name
                let change = DLChange(at: Date(), author: authorName, kind: .fileAttached(name: name))
                item.history.insert(change, at: 0)
                uploadedFiles[localFileURL] = (url, change)
            } catch {
                Feedback.saved(false)
                return error.localizedDescription
            }
        }
        if let auditId = item.siteAuditId,
           let audit = siteAudits.first(where: { $0.id == auditId }) {
            item.siteAuditTitle = WorkAccess.siteAuditRef(audit).title
        }
        // The person changed this deadline again while its file uploaded: the form's changes go on their newer copy.
        var base = opened
        if let opened {
            let newest = ownEdits.newest(of: opened)
            if newest != opened {
                item = item.changes(since: opened, on: newest)
                base = newest
            }
        }
        return await withCheckedContinuation { answer in
            store.upsert(item, opened: base) { answer.resume(returning: $0) }
        }
    }

    /// The alerts of this phone. The inbox rows are written when Deadlines is opened and after each save.
    private func syncDeadlineAlerts(_ items: [DLDeadline]) async {
        // Without a signal this page shows the phone's own copy, which may be older than the inbox rows: the alerts stay.
        guard smartCache.isOnline else { return }
        await notificationService.syncDeadlineAlerts(items: items, projectName: projectNotificationName)
    }

    /// RULEBOOK 1.188.0 §13 (67): the reminder and due morning rows of a deadline once it is saved.
    private func writeReminderRows(previous: DLDeadline?, saved: DLDeadline, organizationId: String) {
        let earlier = reminderRowsTask
        let notices = notificationService
        let projectName = projectNotificationName
        reminderRowsTask = Task { @MainActor in
            await earlier?.value
            await notices.saveDeadlineReminderRows(
                previous: previous, deadline: saved, projectName: projectName, organizationId: organizationId
            )
        }
    }

    private func notifyNewAssignees(previous: DLDeadline?, current: DLDeadline) async {
        let oldIds = Set(previous?.assigneeUserIds ?? [])
        let added = current.assigneeUserIds.filter { !oldIds.contains($0) }
        guard !added.isEmpty else { return }
        await notificationService.notifyDeadlineAssigned(
            deadlineId: current.id,
            title: current.title,
            projectName: projectNotificationName,
            assignedUserIds: added,
            createdBy: authorName
        )
    }
}

/// Loading-state copy of the Deadlines page's navy header (same title block, stat
/// row and progress track) so the page doesn't jump when the list arrives.
/// Counts are not known yet, so the stat row and caption are shown as placeholders.
private struct DeadlinesLoadingNavyHeader: View {
    let contextName: String
    let contextRef: String
    let contextKind: String

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                PPNavyPageTitle(
                    eyebrow: "\(contextRef) · \(contextKind)",
                    title: contextName
                )
                Spacer(minLength: 8)
                PPIconTile(symbol: "calendar.badge.clock", family: .plan, size: 40)
            }

            HStack(alignment: .top, spacing: 14) {
                PPStat(value: "0", label: "Deadlines")
                PPStatDivider()
                PPStat(value: "0", label: "Met")
                PPStatDivider()
                PPStat(value: "0", label: "Overdue")
            }
            .fixedSize(horizontal: false, vertical: true)
            .redacted(reason: .placeholder)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                PPOnNavyProgressBar(fraction: 0)
                Text("0 of 0 deadlines met")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(PPColor.onNavySecondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .redacted(reason: .placeholder)
            }
            .accessibilityHidden(true)
        }
        .padding(.horizontal, PPMetrics.screenGutter)
        .padding(.top, 4)
    }
}

/// Same light rounded sheet the loaded Deadlines page uses. Visual only.
private struct DeadlinesLoadingContentSheet: ViewModifier {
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

extension DLStore {
    /// Persistence hook used by the live Deadlines tab after in-sheet mutations (progress / complete / reschedule).
    func bindPersistence(
        persist: @escaping ([DLDeadline], DLDeadlineEdit) async -> Void,
        syncNotifications: @escaping ([DLDeadline]) async -> Void
    ) {
        onItemsChanged = { [weak self] items, edit in
            Task {
                await persist(items, edit)
                // What stands after the save: a change that was refused is off the list again and sets no alert.
                await syncNotifications(self?.items ?? items)
            }
        }
    }
}

/// What the Deadlines screen shows when a save finishes (review of #242). Saves run one after another, and the person
/// may edit again while one is in flight. A deadline still exactly as this save sent it takes `saved` (the stored copy,
/// or the base when the save failed); one changed, added or deleted on screen since stays as it is; a deadline the
/// stored list has that this save neither sent nor shows (added on another device) is added. Screen plumbing only.
enum DeadlineScreenMerge {
    static func screenAfterSave(sent: [DLDeadline], saved: [DLDeadline], onScreen: [DLDeadline]) -> [DLDeadline] {
        let sentById = Dictionary(sent.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let savedById = Dictionary(saved.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var out: [DLDeadline] = []
        for item in onScreen {
            if let was = sentById[item.id], was == item {
                if let fresh = savedById[item.id] { out.append(fresh) }
            } else {
                out.append(item)
            }
        }
        let shown = Set(onScreen.map(\.id))
        let sentIds = Set(sent.map(\.id))
        for fresh in saved where !shown.contains(fresh.id) && !sentIds.contains(fresh.id) {
            out.append(fresh)
        }
        return out
    }
}

/// One wait for the server's answer to a deadline save (point 33). `wait` gives the answer, or after `seconds` throws
/// `BoundedWait.TimedOut` ("No answer from the server after 15 seconds. Check your connection and try again."); the save
/// itself goes on, and `late` hears of one that was accepted after all.
final class DeadlineSaveAnswer {
    private var result: FirebaseBackend.DeadlineSaveResult?
    private var given = false

    func wait(
        seconds: Double = FirestoreWriteAck.defaultTimeoutSeconds,
        late: @escaping (FirebaseBackend.DeadlineSaveResult) -> Void,
        _ save: @escaping (_ stored: @escaping (FirebaseBackend.DeadlineSaveResult) -> Void) async throws -> Void
    ) async throws -> FirebaseBackend.DeadlineSaveResult {
        do {
            try await FirestoreWriteAck.run(timeoutSeconds: seconds, onSettledAfterTimeout: { _ in
                guard !self.given, let result = self.result, result.message == nil else { return }
                self.given = true
                late(result)
            }) {
                try await save { self.result = $0 }
            }
        } catch is FirestoreWriteAck.TimedOut {
            // The deadline is stored; only the job's list of assigned people still waits, and Firestore sends that itself.
        }
        guard let result else { throw BoundedWait.TimedOut(seconds: seconds) }
        given = true
        return result
    }
}
