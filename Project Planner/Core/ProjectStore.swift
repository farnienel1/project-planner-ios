//
//  ProjectStore.swift
//  Project Planner
//
//  Created by Assistant on 29/09/2025.
//

import Foundation
import Combine
import FirebaseFirestore
import FirebaseAuth

@MainActor
class ProjectStore: ObservableObject {
    @Published var projects: [Project] = [] {
        // RULEBOOK 1.10.0 §17: the loaded jobs feed `canWriteBooking` and the job fields of the read context (1.33.0:
        // every manager reads every booking, so `bookingQueryPlan` no longer depends on them).
        didSet {
            JobAccessContext.updateJobs(projects)
            revision &+= 1
        }
    }
    /// Bumped on every change to `projects`, so booking-flow conflict labels can be memoised per data version.
    private(set) var revision = 0
    /// The last read of the `smallWorks` collection (load or listener), every document the rulebook reader accepted.
    /// `smallWorks` lists from `projects`, plus any of these whose id a `projects` document also holds (that id is
    /// kept once in `projects`, as the project): web lists each collection on its own screen, so neither is lost.
    @Published private(set) var smallWorksDocuments: [Project] = [] {
        // RULEBOOK 1.91.0 (review of #305): small works feed the Tasks visibility memo too.
        didSet { revision &+= 1 }
    }
    @Published var clients: [Client] = []
    @Published var jobTypes: Set<String> = []
    @Published var isLoading: Bool = false
    /// The organisation whose jobs load last finished (read or failed). Warnings wait for it.
    private(set) var finishedLoadOrganizationId: String?
    /// The organisation whose projects and small works the server answered in the last `loadData`; nil when either read
    /// failed or this phone's own copy answered it. The Weekly report waits for it (RULEBOOK 1.176.0 §7).
    private(set) var serverReadOrganizationId: String?
    @Published var errorMessage: String?
    @Published var isOffline: Bool = false
    /// True when the latest Firebase read was empty/failed and the list is coming from memory or disk.
    @Published var lastWorkLoadUnreliable: Bool = false
    /// The last read of the clients failed: an empty list says so, never "No Clients Added Yet".
    @Published private(set) var clientsNotRead = false
    
    private let persistenceService: PersistenceService
    private var firebaseBackend: FirebaseBackend?
    private var readPlanObserver: NSObjectProtocol?
    private var readPlanOrganizationId: String?
    private var notificationService: NotificationService?
    private var smartCache: SmartCacheService?
    private var cancellables = Set<AnyCancellable>()
    private var didAttemptOrgAutoSwitch = false
    private var pendingReloadAfterCurrentLoad = false
    private var loadGeneration = 0
    /// Jobs and clients this device just created whose save has not finished. A listener snapshot taken before
    /// the create reached Firestore must not drop them (the create would then never be written).
    private var pendingCreateIds = Set<UUID>()
    /// Server snapshots each job listener delivered (`false` projects, `true` small works). `loadData` compares the
    /// count before and after its read, so an older one-off read never replaces a newer listener snapshot.
    private var liveServerSnapshots: [Bool: Int] = [:]
    /// Jobs this device deleted (`collection|id`): a removal check never puts one back.
    private var locallyDeletedJobKeys = Set<String>()
    /// Bumped on an organisation switch: a removal check started for the previous company never restores into the next.
    private var organizationEpoch = 0
    /// Jobs (`jobKey`) with an edit whose save has not been answered yet.
    private var editsUnderway: [String: JobEditsUnderway] = [:]

    #if DEBUG
    /// Tests only: answers the server write of a job (the row and the copy it is compared with): nil when it was stored,
    /// else why not. The save runs its real path without a server.
    var workWriteTestSeam: ((_ work: Project, _ previous: Project?) async -> String?)?
    #endif

    /// What a server read of one job document found (`confirmJobs`).
    enum ServerJobRead: Equatable {
        case exists(Project)
        case gone
        /// The read failed (offline, refused): nothing is concluded and the row stays removed.
        case unknown
    }

    /// Reads one job document from the server (never the device cache). Tests replace it; the app uses
    /// `FirebaseBackend.readJobDocumentFromServer`.
    var serverJobRead: ((_ smallWorks: Bool, _ documentId: String) async -> ServerJobRead)?
    /// Deletes one client on the server. Tests replace it; the app uses `FirebaseBackend.deleteClient`.
    var serverClientDelete: ((_ client: Client) async throws -> Void)?
    /// The last removal check, so tests can wait for it.
    private(set) var removalCheckTask: Task<Void, Never>?
    /// Whether this viewer's job listener reads the whole collection (`jobQueryPlan` "all"). Tests replace it; the app
    /// asks `FirebaseBackend.jobReadSources`.
    var readsWholeJobCollectionCheck: ((_ smallWorks: Bool) -> Bool)?
    /// Jobs (`collection|id`) a server read confirmed still exist after a snapshot dropped them, with when. Within
    /// `confirmedJobKeepSeconds` a later snapshot that drops one again keeps it without another read (no flicker and no
    /// read loop while the listener's view still lacks it); after that it is read again. A `.gone` read or a local
    /// delete removes the entry.
    private var confirmedLiveJobs: [String: Date] = [:]
    static let confirmedJobKeepSeconds: TimeInterval = 300
    /// The clock for `confirmedLiveJobs` (tests move it).
    var now: () -> Date = { Date() }

    /// RULEBOOK 1.38.0 §27 self-heal (review fix): a data-check reload of one collection forgets the jobs of that
    /// collection a server read confirmed recently, so a job deleted on another device within
    /// `confirmedJobKeepSeconds` leaves on the reloaded listener's snapshot instead of being kept as "confirmed".
    func forgetConfirmedJobs(smallWorks: Bool) {
        confirmedLiveJobs = Self.confirmedJobsKept(confirmedLiveJobs, forgetting: smallWorks ? .smallWorks : .projects)
    }

    /// `confirmed` without the entries of `kind` (keys are `collection|id`, `jobKey`). Pure, for tests.
    static func confirmedJobsKept(_ confirmed: [String: Date], forgetting kind: JobKind) -> [String: Date] {
        let prefix = "\(kind.rawValue)|"
        return confirmed.filter { !$0.key.hasPrefix(prefix) }
    }

    private static func jobKey(_ job: Project) -> String {
        "\(job.sourceCollection.rawValue)|\(job.id.uuidString)"
    }

    private func isPermissionDeniedError(_ error: Error?) -> Bool {
        guard let nsError = error as NSError? else { return false }
        return nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 7
    }
    
    init(persistenceService: PersistenceService? = nil) {
        self.persistenceService = persistenceService ?? PersistenceService()
        
        // Listen for user sign in/out notifications
        NotificationCenter.default.addObserver(
            forName: .userDidSignIn,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            // Persistence key only — do not loadData here. Launch/org bootstrap owns the first load.
            // Calling loadData on sign-in + organizationDidLoad + bootstrap triple-loads and jetsams Simulator.
            if let userId = notification.object as? String {
                Task { @MainActor [weak self] in
                    self?.persistenceService.setCurrentUser(userId)
                }
            }
        }
        
        NotificationCenter.default.addObserver(
            forName: .userDidSignOut,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                // 12 Dec (owner report: 6 of 9 projects after signing in again, until the app was closed): sign-out
                // empties the jobs, as an organisation switch does, and reads nothing from disk. The next account's
                // bootstrap loads its own jobs; nothing of this session carries over.
                self?.persistenceService.setCurrentUser(nil)
                self?.discardInMemoryForOrganizationSwitch()
            }
        }
        
        NotificationCenter.default.addObserver(
            forName: .organizationDidLoad,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Initial launch: PlannerStoreWiring.bootstrapOrgDataIfNeeded owns the first load.
                // Reloading here too stacks duplicate Firebase reads and jetsams the Simulator.
                guard self.firebaseBackend?.hasBootstrappedOrgDataLoad == true else {
                    print("🔥🔥🔥 DEBUG: ProjectStore skipping organizationDidLoad reload (pre-bootstrap)")
                    return
                }
                print("🔥🔥🔥 DEBUG: ProjectStore ignoring organizationDidLoad reload (bootstrap owns loads)")
            }
        }

        // No `.syncOfflineChanges` observer: projects, small works and clients are online-only edits
        // (RULEBOOK §2), so there is nothing to replay. Re-saving every in-memory record on foreground
        // overwrote web edits from a stale copy and re-created jobs and clients deleted on web.
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
    }
    
    func setCurrentUser(_ userId: String?) {
        persistenceService.setCurrentUser(userId)
        loadData()
    }
    
    func setFirebaseBackend(_ firebaseBackend: FirebaseBackend) {
        guard LaunchStartupPolicy.shouldRewireStore(isSameInstance: self.firebaseBackend === firebaseBackend) else { return }
        print("🔥🔥🔥 DEBUG: ProjectStore.setFirebaseBackend called - Firebase backend connected!")
        self.firebaseBackend = firebaseBackend
    }
    
    func setNotificationService(_ service: NotificationService) {
        self.notificationService = service
    }
    
    func setSmartCache(_ smartCache: SmartCacheService) {
        self.smartCache = smartCache
        self.isOffline = !smartCache.isOnline
    }
    
    private func creatorDisplayNameForNotifications() -> String {
        // RULEBOOK 1.134.0 §13 (row 14): the signed-in profile's `noticePersonName` (name, else email).
        if let me = notificationService?.signedInProfile { return me.noticeName }
        guard let fb = firebaseBackend else { return CanonicalBusinessEngine.noticePersonUnknownName }
        if let name = fb.currentUser?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        if let email = fb.currentUser?.email, !email.isEmpty { return email }
        return CanonicalBusinessEngine.noticePersonUnknownName
    }
    
    // MARK: - Data Loading
    
    func loadData() {
        if isLoading {
            // During bootstrap a second kick must not queue another full projects storm.
            if firebaseBackend?.isBootstrappingOrgDataLoad == true {
                print("🔥🔥🔥 DEBUG: ProjectStore loadData ignored (already loading during bootstrap); not queueing follow-up")
                return
            }
            pendingReloadAfterCurrentLoad = true
            print("🔥🔥🔥 DEBUG: ProjectStore loadData ignored (already loading); queued one follow-up reload")
            return
        }

        isLoading = true
        errorMessage = nil
        lastWorkLoadUnreliable = false
        pendingReloadAfterCurrentLoad = false
        loadGeneration += 1
        let generation = loadGeneration
        let loadingOrganizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId
        
        Task {
            // Add timeout to prevent infinite loading
            let timeoutTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 18_000_000_000)
                if isLoading && loadGeneration == generation {
                    print("🔥🔥🔥 DEBUG: ⚠️ ProjectStore load timeout - forcing completion")
                    isLoading = false
                    errorMessage = "Loading took too long. Check your connection and try again."
                }
            }
            
            defer {
                timeoutTask.cancel()
                if loadGeneration == generation {
                    isLoading = false
                    finishedLoadOrganizationId = loadingOrganizationId
                    if pendingReloadAfterCurrentLoad {
                        pendingReloadAfterCurrentLoad = false
                        // Coalesce follow-ups: one delayed reload max, and only after bootstrap finishes.
                        if firebaseBackend?.hasBootstrappedOrgDataLoad == true,
                           firebaseBackend?.isBootstrappingOrgDataLoad != true {
                            print("🔥🔥🔥 DEBUG: ProjectStore running queued follow-up reload")
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 1_200_000_000)
                                self.loadData()
                            }
                        }
                    }
                }
            }
            
            // Show last-known jobs immediately so a slow/failed Firebase read cannot blank the UI.
            let diskCache = await hydrateFromLocalCacheIfNeeded(generation: generation)

                // Try to load from Firebase first if authenticated
                if let firebaseBackend = firebaseBackend, 
                   firebaseBackend.isAuthenticated {
                    
                    // Wait for organization to load (with timeout)
                    var waitCount = 0
                    while firebaseBackend.currentOrganization == nil && waitCount < 5 {
                        print("🔥🔥🔥 DEBUG: Waiting for organization to load... (\(waitCount + 1)/5)")
                        try? await Task.sleep(nanoseconds: 1_000_000_000) // 1 second
                        waitCount += 1
                    }
                    
                    // Only attempt recovery if organization is still nil
                    if firebaseBackend.currentOrganization == nil {
                        print("🔥🔥🔥 DEBUG: ⚠️ Organization is nil, trying recovery...")
                        if let userId = firebaseBackend.currentUser?.uid,
                           let userEmail = firebaseBackend.currentUser?.email {
                            let recovered = await firebaseBackend.recoverMissingOrganizationLink(userId: userId, userEmail: userEmail)
                            if recovered {
                                print("🔥🔥🔥 DEBUG: ✅ Organization recovered, proceeding with data load")
                            } else {
                                print("🔥🔥🔥 DEBUG: ⚠️ Could not recover organization, will try loading from local storage")
                            }
                        }
                    }
                    
                    // Now try to load with organization (may still be nil if recovery failed)
                    if let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId {
                        print("🔥🔥🔥 DEBUG: ========== LOADING DATA FOR ORGANIZATION: \(organizationId) ==========")
                        print("🔥🔥🔥 DEBUG: Organization name: \(firebaseBackend.currentOrganization?.name ?? "N/A")")
                        
                        // Load projects/small works from Firebase, but never wipe existing in-memory data on failed reads.
                        // 1.37.1: a listener server snapshot that arrives while this read runs is newer than it.
                        let (liveProjectsAtStart, liveSmallWorksAtStart) = self.liveServerSnapshotCounts
                        async let projectsOutcome: Result<[Project], Error> = {
                            do {
                                let items = try await withTimeout(seconds: 10) {
                                    try await firebaseBackend.loadProjects(organizationId: organizationId)
                                }
                                return .success(items.filter { !$0.isSmallWorksDocument })
                            } catch {
                                return .failure(error)
                            }
                        }()
                        async let smallWorksOutcome: Result<[Project], Error> = {
                            do {
                                let items = try await withTimeout(seconds: 10) {
                                    try await firebaseBackend.loadSmallWorks(organizationId: organizationId)
                                }
                                return .success(items)
                            } catch {
                                return .failure(error)
                            }
                        }()
                        var loadedProjects = await projectsOutcome
                        var loadedSmallWorks = await smallWorksOutcome

                        // Auth/token races on TestFlight can return a one-shot empty snapshot.
                        // Retry once before deciding the organisation has no work.
                        if case .success(let projects) = loadedProjects,
                           case .success(let smallWorks) = loadedSmallWorks,
                           projects.isEmpty && smallWorks.isEmpty {
                            print("🔥🔥🔥 DEBUG: Both collections empty — retrying Firebase once (auth/token race)")
                            try? await Task.sleep(nanoseconds: 1_200_000_000)
                            loadedProjects = await {
                                do {
                                    let items = try await withTimeout(seconds: 10) {
                                        try await firebaseBackend.loadProjects(organizationId: organizationId)
                                    }
                                    return .success(items.filter { !$0.isSmallWorksDocument })
                                } catch {
                                    return .failure(error)
                                }
                            }()
                            loadedSmallWorks = await {
                                do {
                                    let items = try await withTimeout(seconds: 10) {
                                        try await firebaseBackend.loadSmallWorks(organizationId: organizationId)
                                    }
                                    return .success(items)
                                } catch {
                                    return .failure(error)
                                }
                            }()
                        }

                        var firebaseProjects: [Project] = []
                        var projectsLoaded = false
                        var projectsError: Error?
                        switch loadedProjects {
                        case .success(let items):
                            firebaseProjects = items
                            projectsLoaded = true
                            print("🔥🔥🔥 DEBUG: ✅ Successfully loaded \(firebaseProjects.count) projects from Firebase (excluding small works)")
                        case .failure(let error):
                            projectsError = error
                            print("🔥🔥🔥 DEBUG: ❌❌❌ ERROR loading projects: \(error.localizedDescription)")
                        }

                        var firebaseSmallWorks: [Project] = []
                        var smallWorksLoaded = false
                        var smallWorksError: Error?
                        switch loadedSmallWorks {
                        case .success(let items):
                            firebaseSmallWorks = items
                            smallWorksLoaded = true
                            print("🔥🔥🔥 DEBUG: ✅ Successfully loaded \(firebaseSmallWorks.count) small works from Firebase")
                        case .failure(let error):
                            smallWorksError = error
                            print("🔥🔥🔥 DEBUG: ❌❌❌ ERROR loading small works: \(error.localizedDescription)")
                        }

                        let cachedProjects = diskCache.projects.filter { !$0.isSmallWorksDocument }
                        let cachedSmallWorks = diskCache.projects.filter { $0.isSmallWorksDocument }
                        guard loadGeneration == generation else { return }
                        serverReadOrganizationId = projectsLoaded && smallWorksLoaded
                            && firebaseBackend.jobCollectionsReadFromCache.isEmpty ? organizationId : nil
                        let merged = self.applyWorkLoad(
                            remoteProjects: projectsLoaded ? firebaseProjects : nil,
                            remoteSmallWorks: smallWorksLoaded ? firebaseSmallWorks : nil,
                            liveSnapshotsAtStart: (projects: liveProjectsAtStart, smallWorks: liveSmallWorksAtStart),
                            cachedProjects: cachedProjects,
                            cachedSmallWorks: cachedSmallWorks
                        )
                        let usedFallback =
                            (!projectsLoaded || (firebaseProjects.isEmpty && merged.contains { !$0.isSmallWorksDocument })) ||
                            (!smallWorksLoaded || (firebaseSmallWorks.isEmpty && merged.contains { $0.isSmallWorksDocument }))
                        lastWorkLoadUnreliable = (usedFallback && !merged.isEmpty) || (!projectsLoaded && !smallWorksLoaded)
                        if !projectsLoaded && !smallWorksLoaded {
                            errorMessage = projectsError?.localizedDescription
                                ?? smallWorksError?.localizedDescription
                                ?? "Could not load projects from the server."
                        }
                        if !merged.isEmpty {
                            Task { try? await persistenceService.saveProjectData(projects: merged, clients: self.clients) }
                        }
                        print("🔥🔥🔥 DEBUG: ✅ Total loaded: \(firebaseProjects.count) projects + \(firebaseSmallWorks.count) small works (store=\(merged.count), unreliable=\(lastWorkLoadUnreliable))")
                        
                        if self.projects.isEmpty {
                            print("🔥🔥🔥 DEBUG: ⚠️⚠️⚠️ WARNING: No projects or small works loaded! This could mean:")
                            print("🔥🔥🔥 DEBUG: 1. No data exists in Firebase for this organization")
                            print("🔥🔥🔥 DEBUG: 2. Data exists but is being filtered out due to format issues")
                            print("🔥🔥🔥 DEBUG: 3. Permission issues preventing read access")
                        }
                        
                        // Load clients separately from Firebase (not from projects)
                        let existingClientsBeforeLoad = self.clients
                        do {
                            let (firebaseClients, fromServer) = try await withTimeout(seconds: 10) {
                                try await firebaseBackend.loadClients(organizationId: organizationId)
                            }
                            guard loadGeneration == generation else { return }
                            clientsNotRead = ListNotRead.notRead(rows: firebaseClients.count, fromServer: fromServer)
                            if firebaseClients.isEmpty {
                                // Avoid wiping in-memory clients on transient empty reads.
                                let inferred = extractClientsFromProjects(merged)
                                if !existingClientsBeforeLoad.isEmpty {
                                    self.clients = existingClientsBeforeLoad
                                    print("🔥🔥🔥 DEBUG: Firebase returned 0 clients, preserving \(existingClientsBeforeLoad.count) existing in-memory clients")
                                } else {
                                    self.clients = inferred
                                    print("🔥🔥🔥 DEBUG: Firebase returned 0 clients, using \(inferred.count) inferred clients from projects/small works")
                                }
                            } else {
                                self.clients = firebaseClients
                                print("🔥🔥🔥 DEBUG: Loaded \(firebaseClients.count) clients from Firebase clients collection")
                            }
                        } catch {
                            print("🔥🔥🔥 DEBUG: Error loading clients from Firebase, extracting from projects: \(error.localizedDescription)")
                            // Fallback: extract clients from all loaded work items
                            guard loadGeneration == generation else { return }
                            clientsNotRead = true
                            let inferred = extractClientsFromProjects(merged)
                            self.clients = inferred.isEmpty ? existingClientsBeforeLoad : inferred
                        }
                        
                        // Load job types from Firebase
                        let existingJobTypesBeforeLoad = self.jobTypes
                        do {
                            let firebaseJobTypes = try await withTimeout(seconds: 5) {
                                try await firebaseBackend.loadJobTypes(organizationId: organizationId)
                            }
                            let recovered = jobTypesRecoveredFromWorks(merged)
                            // RULEBOOK 1.8.0 §1: `mergeJobTypeCatalogues` (stored list + names on live jobs + the
                            // restored defaults, canonical names). Fallback below only when the script did not answer.
                            if let shown = Self.jobTypesShown(
                                stored: firebaseJobTypes, onScreen: existingJobTypesBeforeLoad, onJobs: recovered
                            ) {
                                self.jobTypes = shown
                            } else if firebaseJobTypes?.isEmpty ?? true {
                                if !existingJobTypesBeforeLoad.isEmpty {
                                    self.jobTypes = existingJobTypesBeforeLoad.union(recovered)
                                    print("🔥🔥🔥 DEBUG: Firebase returned 0 job types, preserving \(self.jobTypes.count) in-memory/recovered types")
                                } else if !recovered.isEmpty {
                                    self.jobTypes = recovered
                                    print("🔥🔥🔥 DEBUG: Recovered \(recovered.count) job types from live projects/small works")
                                } else {
                                    self.jobTypes = Set(JobType.allCases.map(\.rawValue))
                                    print("🔥🔥🔥 DEBUG: No stored job types; seeding recommended defaults")
                                }
                            } else {
                                self.jobTypes = (firebaseJobTypes ?? []).union(recovered)
                                print("🔥🔥🔥 DEBUG: Loaded \(firebaseJobTypes?.count ?? 0) job types from Firebase (+ \(recovered.count) recovered)")
                            }
                        } catch {
                            let recovered = jobTypesRecoveredFromWorks(merged)
                            if !existingJobTypesBeforeLoad.isEmpty {
                                self.jobTypes = existingJobTypesBeforeLoad.union(recovered)
                            } else if !recovered.isEmpty {
                                self.jobTypes = recovered
                            }
                            print("🔥🔥🔥 DEBUG: Error loading job types from Firebase: \(error.localizedDescription)")
                        }
                        
                        let permissionDeniedWhileLoadingWork =
                            isPermissionDeniedError(projectsError) || isPermissionDeniedError(smallWorksError)
                        let shouldTryOrgAutoSwitch =
                            firebaseBackend.suppressStaleOrganizationCache != true &&
                            !didAttemptOrgAutoSwitch &&
                            (merged.isEmpty || permissionDeniedWhileLoadingWork)

                        if shouldTryOrgAutoSwitch,
                           let userId = firebaseBackend.currentUser?.uid {
                            print("🔥🔥🔥 DEBUG: Work data missing/denied in current org — attempting auto-switch to org with work data")
                            let switched = await firebaseBackend.autoSwitchToOrganizationWithWorkData(
                                userId: userId,
                                currentOrganizationId: organizationId
                            )
                            if switched {
                                didAttemptOrgAutoSwitch = true
                                print("🔥🔥🔥 DEBUG: ✅ Org auto-switch applied. Reloading project data now...")
                                self.loadData()
                                return
                            } else {
                                print("🔥🔥🔥 DEBUG: Org auto-switch found no better org")
                            }
                        }

                        print("🔥🔥🔥 DEBUG: Summary — store now \(self.projects.count) projects, \(self.clients.count) clients (Firebase batches ok: projects=\(projectsLoaded), smallWorks=\(smallWorksLoaded); raw doc counts \(firebaseProjects.count)+\(firebaseSmallWorks.count))")
                    } else {
                        // Organization still nil after recovery attempt - try finding a better org before local fallback.
                        if !didAttemptOrgAutoSwitch, let userId = firebaseBackend.currentUser?.uid {
                            print("🔥🔥🔥 DEBUG: Organization still nil — attempting org auto-switch recovery")
                            let switched = await firebaseBackend.autoSwitchToOrganizationWithWorkData(
                                userId: userId,
                                currentOrganizationId: ""
                            )
                            if switched {
                                didAttemptOrgAutoSwitch = true
                                print("🔥🔥🔥 DEBUG: ✅ Org auto-switch recovery succeeded. Reloading data now...")
                                self.loadData()
                                return
                            }
                        }

                        // Local fallback — never replace known jobs with an empty disk read.
                        print("🔥🔥🔥 DEBUG: Organization still nil after recovery, loading from local storage")
                        applyLocalProjectFallback(diskCache.projects, clients: diskCache.clients)
                        lastWorkLoadUnreliable = !self.projects.isEmpty
                        print("🔥🔥🔥 DEBUG: Loaded \(self.projects.count) projects and \(self.clients.count) clients from local storage")
                    }
                    
                } else {
                    // Fallback to local storage
                    print("🔥🔥🔥 DEBUG: Loading data from local storage (Firebase not available or not authenticated)")
                    applyLocalProjectFallback(diskCache.projects, clients: diskCache.clients)
                    lastWorkLoadUnreliable = !self.projects.isEmpty
                    print("🔥🔥🔥 DEBUG: Loaded \(self.projects.count) projects and \(self.clients.count) clients from local storage")
                }
                
            print("🔥🔥🔥 DEBUG: Finished loading - Total projects: \(self.projects.count), Total clients: \(self.clients.count)")
        }
    }
    
    /// Shows the last saved jobs before Firebase returns. Org-switch sets `suppressStaleOrganizationCache` and skips this.
    func warmLocalCacheForLaunch() async {
        guard firebaseBackend?.suppressStaleOrganizationCache != true else { return }
        // The saved copy is per person (the same value `.userDidSignIn` sets); set it here too, so the read never
        // waits on that notification's main-actor hop and never runs with nobody set (12 Dec review).
        if let person = firebaseBackend?.currentUser?.email, !person.isEmpty {
            persistenceService.setCurrentUser(person)
        }
        guard projects.isEmpty else { return }
        _ = await hydrateFromLocalCacheIfNeeded(generation: loadGeneration)
    }

    /// Live `projects`, `smallWorks`, `clients` and `settings/jobTypes` (one listener each for the organisation),
    /// read through the same readers as the load: `jobs(fromDocuments:)` (`parseWorkDocument`, `workDocuments`),
    /// `clients(fromDocuments:)` (`parseClientDocument`) and `parseJobTypesDocument` + `mergeJobTypeCatalogues`.
    /// A server snapshot replaces that slice, so a job edited or deleted on web is edited or gone here too; that
    /// is also what keeps the in-memory copy from going stale. Cached copy first; offline keeps the last copy.
    func startLiveUpdates(organizationId: String) {
        guard let firebaseBackend else { return }
        observeReadPlan(organizationId: organizationId)
        for smallWorks in [false, true] {
            let collection = smallWorks ? "smallWorks" : "projects"
            // RULEBOOK 1.10.0 §17: the job queries `jobQueryPlan` names; re-planned on `jobReadPlanDidChange`.
            firebaseBackend.listenOrganizationPlan(
                key: collection,
                organizationId: organizationId,
                plan: firebaseBackend.jobReadSources(organizationId: organizationId, collection: collection)
            ) { [weak self] rows, fromCache in
                guard let self else { return }
                // `job(fromCanonical:)` routes by collection: every `smallWorks` document is a small work and every
                // `projects` document a project (one typed "Small Works" reads as CAT A), so this filter keeps the
                // whole snapshot and only guards the slice the listener owns.
                let incoming = FirebaseBackend.jobs(fromDocuments: rows, smallWorks: smallWorks)
                    .filter { ($0.isSmallWorksDocument) == smallWorks }
                self.applyLiveWorkSlice(
                    incoming,
                    smallWorks: smallWorks,
                    fromCache: fromCache,
                    rowCount: LiveSnapshotMerge.readableRowCount(rows)
                )
            }
        }
        firebaseBackend.listenOrganizationQuery(
            key: "clients",
            organizationId: organizationId,
            retryOnFailure: true,
            query: { $0.collection("clients") }
        ) { [weak self] rows, fromCache in
            guard let self else { return }
            let incoming = FirebaseBackend.clients(fromDocuments: rows)
            if !ListNotRead.notRead(rows: incoming.count, fromServer: !fromCache), self.clientsNotRead { self.clientsNotRead = false }
            guard var next = LiveSnapshotMerge.apply(
                existing: self.clients,
                incoming: incoming,
                fromCache: fromCache,
                rowCount: LiveSnapshotMerge.readableRowCount(rows),
                collection: "clients"
            ) else { return }
            let incomingIds = Set(next.map(\.id))
            next += self.clients.filter { self.pendingCreateIds.contains($0.id) && !incomingIds.contains($0.id) }
            guard next != self.clients else { return }
            self.clients = next
            self.persistLiveSnapshotLocally()
        }
        firebaseBackend.listenOrganizationDocument(
            key: "jobTypes",
            organizationId: organizationId,
            retryOnFailure: true,
            document: { $0.collection("settings").document("jobTypes") }
        ) { [weak self] data, fromCache, _ in
            guard let self, let data, !fromCache else { return }
            guard let next = Self.jobTypesShown(
                stored: CanonicalBusinessEngine.parseJobTypesDocument(data).map(Set.init),
                onScreen: self.jobTypes,
                onJobs: self.jobTypesRecoveredFromWorks(self.projects)
            ) else { return }
            if next != self.jobTypes { self.jobTypes = next }
        }
    }

    /// The job types to show (`mergeJobTypeCatalogues`): the stored list, the names on jobs and the standard ones. A stored
    /// list with nothing in it is one whose last type was deleted, so nothing is kept from the screen then; `stored` nil is
    /// "not known", and what is on screen stays. Nil when the script did not answer.
    static func jobTypesShown(stored: Set<String>?, onScreen: Set<String>, onJobs: Set<String>) -> Set<String>? {
        guard let merged = CanonicalBusinessEngine.mergeJobTypeCatalogues(
            stored: Array(stored ?? onScreen), recovered: Array(onJobs)
        ), !merged.isEmpty else { return nil }
        return Set(merged)
    }

    /// RULEBOOK 1.10.0 §17: the job listeners follow the read plan (viewer, an operative's booked job ids).
    private func observeReadPlan(organizationId: String) {
        readPlanOrganizationId = organizationId
        guard readPlanObserver == nil else { return }
        readPlanObserver = NotificationCenter.default.addObserver(forName: .jobReadPlanDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let orgId = self.readPlanOrganizationId,
                      self.firebaseBackend?.currentOrganization?.firestoreDocumentId == orgId else { return }
                self.startLiveUpdates(organizationId: orgId)
            }
        }
    }

    /// The listener server snapshots counted so far (`projects`, `smallWorks`); `loadData` records them before its read.
    var liveServerSnapshotCounts: (projects: Int, smallWorks: Int) {
        (liveServerSnapshots[false, default: 0], liveServerSnapshots[true, default: 0])
    }

    /// 1.37.1: puts a one-off load's reads into the store and returns the store. It starts from the store as it is now,
    /// not as it was before the read. A collection whose listener delivered a server snapshot during the read keeps that
    /// live slice (the read is older and may be the device cache, `ProjectWorksMerge.loadSlice`), and each job the read
    /// holds that the live slice lacks is confirmed with a server read of its own document (`confirmJobs`), so
    /// pull-to-refresh and Force Reload still heal a short list. Nil `remote…` means that read failed.
    @discardableResult
    func applyWorkLoad(
        remoteProjects: [Project]?,
        remoteSmallWorks: [Project]?,
        liveSnapshotsAtStart: (projects: Int, smallWorks: Int),
        cachedProjects: [Project] = [],
        cachedSmallWorks: [Project] = []
    ) -> [Project] {
        let liveNow = liveServerSnapshotCounts
        let projectsLoad = ProjectWorksMerge.loadSlice(
            remote: remoteProjects,
            liveServerSnapshotDuringLoad: liveNow.projects != liveSnapshotsAtStart.projects,
            currentSlice: projects.filter { !$0.isSmallWorksDocument }
        )
        let liveSmallWorksDuringLoad = liveNow.smallWorks != liveSnapshotsAtStart.smallWorks
        let smallWorksLoad = ProjectWorksMerge.loadSlice(
            remote: remoteSmallWorks,
            liveServerSnapshotDuringLoad: liveSmallWorksDuringLoad,
            currentSlice: projects.filter { $0.isSmallWorksDocument }
        )
        var merged = projects
        merged = ProjectWorksMerge.mergeWorkSlice(
            existingAll: merged,
            remoteSlice: projectsLoad.slice,
            cachedSlice: cachedProjects,
            isSmallWorks: false
        )
        merged = ProjectWorksMerge.mergeWorkSlice(
            existingAll: merged,
            remoteSlice: smallWorksLoad.slice,
            cachedSlice: cachedSmallWorks,
            isSmallWorks: true
        )
        if let remoteSmallWorks, !liveSmallWorksDuringLoad { smallWorksDocuments = remoteSmallWorks }
        projects = merged
        if !projectsLoad.toConfirm.isEmpty { confirmJobs(projectsLoad.toConfirm, smallWorks: false) }
        if !smallWorksLoad.toConfirm.isEmpty { confirmJobs(smallWorksLoad.toConfirm, smallWorks: true) }
        return merged
    }

    /// The result of one listener snapshot for one collection's slice (`liveWorkSliceResult`).
    struct LiveWorkSliceResult {
        /// The store's job list after the snapshot; nil when the slice did not change.
        var projects: [Project]?
        /// The last read of the `smallWorks` collection (`ProjectWorksMerge.smallWorksList`); nil when unchanged.
        var smallWorksDocuments: [Project]?
        /// 1.37.1: jobs a server snapshot dropped that the store reads again from the server (`confirmJobs`).
        var toConfirm: [Project] = []
    }

    /// One collection's slice of `projects` (projects or small works) from a listener snapshot — the pure part of
    /// `applyLiveWorkSlice`, so the data-parity fixture (RULEBOOK 1.38.0 §27, `DataParityFixtureTests`) runs this
    /// exact code. Nil when the snapshot must not change anything (`LiveSnapshotMerge.apply`). `keepDropped` says
    /// whether a job a server snapshot dropped stays because a server read confirmed it recently (1.37.1); the rest
    /// of the dropped jobs are returned in `toConfirm` when `wholeCollection` is true.
    static func liveWorkSliceResult(
        projects: [Project],
        smallWorksDocuments: [Project],
        incoming: [Project],
        smallWorks: Bool,
        fromCache: Bool,
        rowCount: Int,
        pendingCreateIds: Set<UUID>,
        wholeCollection: Bool = false,
        keepDropped: (Project) -> Bool = { _ in false }
    ) -> LiveWorkSliceResult? {
        let existingSlice = projects.filter { ($0.isSmallWorksDocument) == smallWorks }
        guard var nextSlice = LiveSnapshotMerge.apply(
            existing: existingSlice,
            incoming: incoming,
            fromCache: fromCache,
            rowCount: rowCount,
            collection: smallWorks ? "smallWorks" : "projects"
        ) else { return nil }
        var result = LiveWorkSliceResult()
        if !fromCache {
            // A job a server read confirmed recently stays (no flicker, no read); any other dropped job is read again.
            for job in ProjectWorksMerge.removedRows(existingSlice: existingSlice, nextSlice: nextSlice)
                where !pendingCreateIds.contains(job.id) {
                if wholeCollection, keepDropped(job) {
                    nextSlice.append(job)
                } else {
                    result.toConfirm.append(job)
                }
            }
            if !wholeCollection { result.toConfirm = [] }
        }
        if smallWorks, smallWorksDocuments != nextSlice { result.smallWorksDocuments = nextSlice }
        let incomingIds = Set(nextSlice.map(\.id))
        nextSlice += existingSlice.filter { pendingCreateIds.contains($0.id) && !incomingIds.contains($0.id) }
        if nextSlice != existingSlice {
            // 1.37.1: beside a new projects slice, the small works documents a projects twin had hidden come back.
            let others = smallWorks
                ? projects.filter { !$0.isSmallWorksDocument }
                : ProjectWorksMerge.smallWorksBesideProjects(store: projects, smallWorksDocuments: result.smallWorksDocuments ?? smallWorksDocuments)
            result.projects = ProjectWorksMerge.uniqueWorks(others + nextSlice)
        }
        return result
    }

    /// One collection's slice of `projects` (projects or small works) from a listener snapshot.
    func applyLiveWorkSlice(_ incoming: [Project], smallWorks: Bool, fromCache: Bool, rowCount: Int) {
        let wholeCollection = fromCache ? false : readsWholeJobCollection(smallWorks: smallWorks)
        let nowDate = now()
        guard let result = Self.liveWorkSliceResult(
            projects: projects,
            smallWorksDocuments: smallWorksDocuments,
            incoming: incoming,
            smallWorks: smallWorks,
            fromCache: fromCache,
            rowCount: rowCount,
            pendingCreateIds: pendingCreateIds,
            wholeCollection: wholeCollection,
            keepDropped: { job in
                let key = Self.jobKey(job)
                guard !self.locallyDeletedJobKeys.contains(key),
                      let confirmedAt = self.confirmedLiveJobs[key],
                      nowDate.timeIntervalSince(confirmedAt) < Self.confirmedJobKeepSeconds else { return false }
                NSLog(
                    "JOB_SNAPSHOT_DROPPED_CONFIRMED_DOCUMENT collection=%@ id=%@ kept (confirmed %.0f s ago)",
                    smallWorks ? "smallWorks" : "projects",
                    job.documentId,
                    nowDate.timeIntervalSince(confirmedAt)
                )
                return true
            }
        ) else { return }
        if !fromCache { liveServerSnapshots[smallWorks, default: 0] += 1 }
        if !result.toConfirm.isEmpty { confirmJobs(result.toConfirm, smallWorks: smallWorks) }
        if let documents = result.smallWorksDocuments { smallWorksDocuments = documents }
        guard let next = result.projects else { return }
        projects = next
        if !fromCache { lastWorkLoadUnreliable = false }
        persistLiveSnapshotLocally()
    }

    /// True when this viewer's job listener is the whole collection (`jobQueryPlan` "all": admins and managers). An
    /// operative's plan is single documents, and a job that leaves it left on purpose, so nothing is read again.
    private func readsWholeJobCollection(smallWorks: Bool) -> Bool {
        if let readsWholeJobCollectionCheck { return readsWholeJobCollectionCheck(smallWorks) }
        guard let backend = firebaseBackend, let orgId = backend.currentOrganization?.firestoreDocumentId else { return true }
        return backend.jobReadSources(organizationId: orgId, collection: smallWorks ? "smallWorks" : "projects").signature == "all"
    }

    /// 1.37.1 (owner report 11 Nov: 1 Carnaby Street missing until a cold start). A server snapshot left these jobs
    /// out, or a one-off load found them while a listener snapshot without them arrived. The store has no other
    /// in-session read of the collection, so a snapshot that dropped a job the server still holds (the SDK can drop a
    /// document from a live query, for example when a rules or token change refuses its re-check) used to keep it off
    /// every list until the app restarted. Each one is read again from the server; one that still exists is put back
    /// (the read also refreshes the device cache, so the listener's next snapshot holds it) and remembered for
    /// `confirmedJobKeepSeconds`.
    ///
    /// Nothing is restored when, after the read: the organisation changed (epoch or open organisation id), the viewer
    /// no longer reads the whole collection (a manager made an operative: the per-document plan would never remove it),
    /// the job was deleted on this device, the server said it is gone or the read failed. When a newer server snapshot of
    /// the collection arrived during the read, the job is read once more against it (it would not be checked again:
    /// that snapshot's removals are taken from a store already without it); a second change skips it.
    private func confirmJobs(_ candidates: [Project], smallWorks: Bool) {
        let epoch = organizationEpoch
        let backend = firebaseBackend
        let orgId = backend?.currentOrganization?.firestoreDocumentId
        let read: (Bool, String) async -> ServerJobRead = serverJobRead ?? { small, documentId in
            guard let backend, let orgId else { return .unknown }
            return await backend.readJobDocumentFromServer(organizationId: orgId, smallWorks: small, documentId: documentId)
        }
        let previous = removalCheckTask
        removalCheckTask = Task { @MainActor [weak self] in
            await previous?.value
            for job in candidates {
                guard let self else { return }
                let key = Self.jobKey(job)
                var restored: Project?
                for attempt in 1...2 {
                    guard self.restoreStillAllowed(key: key, epoch: epoch, orgId: orgId, smallWorks: smallWorks) else { break }
                    let stamp = self.liveServerSnapshots[smallWorks, default: 0]
                    let result = await read(smallWorks, job.documentId)
                    guard self.restoreStillAllowed(key: key, epoch: epoch, orgId: orgId, smallWorks: smallWorks) else { break }
                    switch result {
                    case .gone:
                        self.confirmedLiveJobs[key] = nil
                    case .unknown:
                        break
                    case let .exists(fresh):
                        guard fresh.isSmallWorksDocument == smallWorks else { break }
                        if self.liveServerSnapshots[smallWorks, default: 0] != stamp {
                            NSLog(
                                "JOB_RESTORE_SKIPPED_NEWER_SNAPSHOT collection=%@ id=%@ attempt=%ld",
                                smallWorks ? "smallWorks" : "projects",
                                fresh.documentId,
                                attempt
                            )
                            continue
                        }
                        restored = fresh
                    }
                    break
                }
                guard let fresh = restored else { continue }
                let sameRecord: (Project) -> Bool = { $0.id == fresh.id && $0.sourceCollection == fresh.sourceCollection }
                if smallWorks, !self.smallWorksDocuments.contains(where: sameRecord) {
                    self.smallWorksDocuments.append(fresh)
                }
                let repeatRestore = self.confirmedLiveJobs[key] != nil
                self.confirmedLiveJobs[key] = self.now()
                guard !self.projects.contains(where: sameRecord) else { continue }
                NSLog(
                    "JOB_SNAPSHOT_DROPPED_LIVE_DOCUMENT collection=%@ id=%@ restored from a server read%@",
                    smallWorks ? "smallWorks" : "projects",
                    fresh.documentId,
                    repeatRestore ? " (again)" : ""
                )
                self.projects = ProjectWorksMerge.uniqueWorks(self.projects + [fresh])
                self.persistLiveSnapshotLocally()
            }
        }
    }

    /// A removal check may still restore `key`: same organisation (epoch and open organisation id), the viewer still
    /// reads the whole collection, and the job was not deleted on this device.
    private func restoreStillAllowed(key: String, epoch: Int, orgId: String?, smallWorks: Bool) -> Bool {
        organizationEpoch == epoch
            && firebaseBackend?.currentOrganization?.firestoreDocumentId == orgId
            && readsWholeJobCollection(smallWorks: smallWorks)
            && !locallyDeletedJobKeys.contains(key)
    }

    private func persistLiveSnapshotLocally() {
        smartCache?.cacheProjects(projects)
        smartCache?.cacheClients(clients)
        let projects = self.projects, clients = self.clients
        Task { try? await persistenceService.saveProjectData(projects: projects, clients: clients) }
    }

    func discardInMemoryForOrganizationSwitch() {
        loadGeneration += 1
        organizationEpoch += 1
        liveServerSnapshots = [:]
        locallyDeletedJobKeys = []
        confirmedLiveJobs = [:]
        editsUnderway = [:]
        pendingReloadAfterCurrentLoad = false
        isLoading = false
        finishedLoadOrganizationId = nil
        serverReadOrganizationId = nil
        projects = []
        smallWorksDocuments = []
        clients = []
        clientsNotRead = false
        jobTypes = []
        errorMessage = nil
    }

    // Helper function to add timeout to async operations
    private func hydrateFromLocalCacheIfNeeded(generation: Int) async -> (projects: [Project], clients: [Client]) {
        guard loadGeneration == generation else { return ([], []) }
        if firebaseBackend?.suppressStaleOrganizationCache == true {
            return ([], [])
        }
        do {
            let cached = try await persistenceService.loadProjectData()
            if self.projects.isEmpty && !cached.projects.isEmpty {
                self.projects = cached.projects
                print("🔥🔥🔥 DEBUG: Hydrated \(cached.projects.count) jobs from local disk before Firebase")
            }
            if self.clients.isEmpty && !cached.clients.isEmpty {
                self.clients = cached.clients
            }
            return cached
        } catch {
            print("🔥🔥🔥 DEBUG: Local project hydrate failed: \(error.localizedDescription)")
            return (self.projects, self.clients)
        }
    }

    private func applyLocalProjectFallback(_ projects: [Project], clients: [Client]) {
        if !projects.isEmpty {
            self.projects = projects
        }
        if !clients.isEmpty {
            self.clients = clients
        }
    }

    private func withTimeout<T>(seconds: Double, operation: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw NSError(domain: "TimeoutError", code: -1, userInfo: [NSLocalizedDescriptionKey: "Operation timed out after \(seconds) seconds"])
            }

            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw NSError(domain: "TimeoutError", code: -1, userInfo: [NSLocalizedDescriptionKey: "Operation finished without a result"])
            }
            return result
        }
    }
    
    private func loadSampleData() {
        let sampleClients = Client.defaultClients
        let sampleProjects = createSampleProjects(with: sampleClients)
        
        self.projects = sampleProjects
        self.clients = sampleClients
    }
    
    private func loadDemoData() -> [Project]? {
        let userDefaults = UserDefaults.standard
        guard let data = userDefaults.data(forKey: "demo@projectplanner.com_projects"),
              let demoProjects = try? JSONDecoder().decode([Project].self, from: data) else {
            return nil
        }
        return demoProjects
    }
    
    private func extractClientsFromProjects(_ projects: [Project]) -> [Client] {
        let uniqueClients = Set(projects.map { $0.client })
        return Array(uniqueClients)
    }
    
    private func createSampleProjects(with clients: [Client]) -> [Project] {
        let date = Date()
        let nextWeek = Calendar.current.date(byAdding: .day, value: 7, to: date) ?? date
        
        var components = DateComponents()
        components.day = 31
        components.month = 10
        components.year = Calendar.current.component(.year, from: Date())
        let oct31 = Calendar.current.date(from: components) ?? nextWeek
        
        components.month = 3
        components.day = 3
        components.year = Calendar.current.component(.year, from: Date()) + 1
        let march3 = Calendar.current.date(from: components) ?? nextWeek
        
        return [
            Project(
                jobNumber: "C646",
                siteName: "Lancelot Place",
                siteAddress: "8 Lancelot Place, SW7 1DR, London",
                client: clients.first { $0.name == "RED Construction" } ?? clients[0],
                startDate: date,
                endDate: oct31,
                jobType: .catA,
                manager: .na,
                isLive: true
            ),
            Project(
                jobNumber: "C709",
                siteName: "Tower Hotel",
                siteAddress: "Tower Hotel, St Katherine's Way, E1W 1LD",
                client: clients.first { $0.name == "RED Construction" } ?? clients[0],
                startDate: Calendar.current.date(byAdding: .month, value: -2, to: date) ?? date,
                endDate: march3,
                jobType: .catA,
                manager: .na,
                isLive: true
            ),
            Project(
                jobNumber: "C842",
                siteName: "Ferrari Garage Temps",
                siteAddress: "133-135 Old Brompton Road, SW7 3RP",
                client: clients.first { $0.name == "Pryer Construction" } ?? clients[1],
                startDate: Calendar.current.date(byAdding: .day, value: -5, to: date) ?? date,
                endDate: Calendar.current.date(byAdding: .day, value: 3, to: date) ?? nextWeek,
                jobType: .smallWorks,
                manager: .na,
                isLive: true
            )
        ]
    }
    
    // MARK: - Project Operations
    
    func addProject(_ project: Project) async throws {
        print("🔥🔥🔥 DEBUG: ========== ADD PROJECT START ==========")
        print("🔥🔥🔥 DEBUG: addProject called with project: \(project.siteName)")
        print("🔥🔥🔥 DEBUG: Project ID: \(project.id.uuidString)")
        print("🔥🔥🔥 DEBUG: Current projects count before adding: \(projects.count)")
        
        // Add to local array first
        listNewJob(project)
        pendingCreateIds.insert(project.id)
        defer { pendingCreateIds.remove(project.id) }
        print("🔥🔥🔥 DEBUG: Current projects count after adding: \(projects.count)")
        
        // CRITICAL: Save immediately with retry logic and check result
        let saveResult = await saveDataWithRetry(.createWork(project), description: "adding project \(project.siteName)")
        
        // Check if save was successful
        switch saveResult {
        case .success(let refusal):
            if let refusal { throw await undoUnsavedCreate(project, refusal: refusal) }
            print("🔥🔥🔥 DEBUG: ✅ Save operation completed successfully")
            if firebaseBackend?.isAuthenticated == true,
               firebaseBackend?.currentOrganization != nil {
                await notificationService?.notifyProjectCreated(
                    projectId: project.id,
                    siteName: project.siteName,
                    jobNumber: project.jobNumber,
                    createdBy: creatorDisplayNameForNotifications()
                )
            }
        case .failure(let error):
            print("🔥🔥🔥 DEBUG: ❌❌❌ Save operation failed: \(error.localizedDescription)")
            // Remove from local array if save failed
            projects.removeAll { $0.id == project.id }
            throw error
        }
        
        // A create writes once. The live projects listener shows the saved job; no sleep, reload or re-save (a
        // second create could re-create a job deleted on another device in between).
        print("🔥🔥🔥 DEBUG: ========== ADD PROJECT END ==========")
    }
    
    static let companyNotLoadedMessage = "Not saved: your company has not loaded yet. Please try again."

    /// Create pressed again on the same open form sends the same id (`newJobId`): one row and one document, never two.
    private func listNewJob(_ job: Project) {
        projects.removeAll { $0.id == job.id }
        projects.append(job)
    }

    /// A new job the server does not have is not a job: it goes off the list and out of the local copy, nobody is told
    /// about it, and the form stays open with the reason (web `ProjectForm`). It is never sent later on its own.
    private func undoUnsavedCreate(_ job: Project, refusal: String) async -> RecordEditRefusedError {
        projects.removeAll { $0.id == job.id }
        try? await persistenceService.saveProjectData(projects: projects, clients: clients)
        return RecordEditRefusedError(message: refusal)
    }

    func addSmallWorks(_ smallWork: Project) async throws {
        print("🔥🔥🔥 DEBUG: ========== ADD SMALL WORKS START ==========")
        print("🔥🔥🔥 DEBUG: addSmallWorks called with small works: \(smallWork.siteName)")
        print("🔥🔥🔥 DEBUG: Small Works ID: \(smallWork.id.uuidString)")
        print("🔥🔥🔥 DEBUG: Current projects count before adding: \(projects.count)")
        
        // Add to local array first
        listNewJob(smallWork)
        pendingCreateIds.insert(smallWork.id)
        defer { pendingCreateIds.remove(smallWork.id) }
        print("🔥🔥🔥 DEBUG: Current projects count after adding: \(projects.count)")
        
        // CRITICAL: Wait for organization before saving
        let organizationId = await DataPersistenceManager.shared.waitForOrganization(
            firebaseBackend: firebaseBackend,
            maxWaitSeconds: 15
        )
        
        guard let organizationId = organizationId,
              let firebaseBackend = firebaseBackend else {
            print("🔥🔥🔥 DEBUG: ⚠️ Cannot save small works to Firebase - organization not loaded.")
            throw await undoUnsavedCreate(smallWork, refusal: Self.companyNotLoadedMessage)
        }
        
        // CRITICAL: Ensure user document has organizationId before saving
        // This prevents "user not linked to organization" errors
        print("🔥🔥🔥 DEBUG: [addSmallWorks] Ensuring user document is linked to organization: \(organizationId)")
        do {
            try await firebaseBackend.ensureUserDocumentLinked(organizationId: organizationId)
            print("🔥🔥🔥 DEBUG: [addSmallWorks] ✅ User document verified/updated with organizationId")
            // Wait a moment for the update to propagate in Firestore
            try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds
        } catch {
            print("🔥🔥🔥 DEBUG: [addSmallWorks] ⚠️ Could not ensure user document is linked: \(error.localizedDescription)")
            let nsError = error as NSError
            if nsError.domain == "FIRFirestoreErrorDomain" && nsError.code == 7 {
                print("🔥🔥🔥 DEBUG: [addSmallWorks] ⚠️ Permission denied - this is OK, validation will check organization members")
            } else {
                // Try recovery as fallback
                print("🔥🔥🔥 DEBUG: [addSmallWorks] Attempting recovery as fallback...")
                if let userId = firebaseBackend.currentUser?.uid,
                   let userEmail = firebaseBackend.currentUser?.email {
                    let recovered = await firebaseBackend.recoverMissingOrganizationLink(userId: userId, userEmail: userEmail)
                    if recovered {
                        print("🔥🔥🔥 DEBUG: [addSmallWorks] ✅ Recovered organization link via fallback")
                        await firebaseBackend.loadUserOrganization(userId: userId)
                        // Wait for organization to load
                        try? await Task.sleep(nanoseconds: 500_000_000) // 0.5 seconds
                    } else {
                        print("🔥🔥🔥 DEBUG: [addSmallWorks] ⚠️ Recovery also failed - continuing anyway (validation will check members)")
                    }
                }
            }
        }
        
        // Save to local storage first
        do {
            try await persistenceService.saveProjectData(projects: projects, clients: clients)
            print("🔥🔥🔥 DEBUG: Small Works saved to local storage")
        } catch {
            print("🔥🔥🔥 DEBUG: ⚠️ Failed to save to local storage: \(error.localizedDescription)")
        }
        
        // CRITICAL: Save Small Works directly to Firebase (same pattern as addProject)
        let saveResult = await DataPersistenceManager.shared.saveWithRetry(
            operation: {
                try await firebaseBackend.saveSmallWorks(smallWork, organizationId: organizationId, mode: .create)
            },
            description: "saving small works \(smallWork.siteName)",
            onSuccess: { _ in
                print("🔥🔥🔥 DEBUG: ✅ Small Works saved successfully to Firebase")
            },
            onFailure: { error in
                print("🔥🔥🔥 DEBUG: ❌ Failed to save Small Works: \(error.localizedDescription)")
            }
        )
        
        // Check if save was successful
        switch saveResult {
        case .success:
            print("🔥🔥🔥 DEBUG: ✅ Save operation completed successfully")
            if firebaseBackend.isAuthenticated,
               firebaseBackend.currentOrganization != nil {
                await notificationService?.notifySmallWorksCreated(
                    smallWorkId: smallWork.id,
                    siteName: smallWork.siteName,
                    jobNumber: smallWork.jobNumber,
                    createdBy: creatorDisplayNameForNotifications()
                )
            }
        case .failure(let error):
            print("🔥🔥🔥 DEBUG: ❌❌❌ Save operation failed: \(error.localizedDescription)")
            // Remove from local array if save failed
            projects.removeAll { $0.id == smallWork.id }
            throw error
        }
        
        // A create writes once. The live small works listener shows the saved job; no sleep, reload or re-save.
        print("🔥🔥🔥 DEBUG: ========== ADD SMALL WORKS END ==========")
    }
    
    /// `editedFrom` is the copy the editor opened with: only the fields changed from it are written, so a change
    /// another device saved meanwhile to a field this editor did not touch is not overwritten (launch data audit #5).
    /// Without it, the store copy at save time is the base (as before). True when the company's data has it.
    @discardableResult
    func updateProject(_ project: Project, editedFrom base: Project? = nil) async -> Bool {
        // A `projects` and a `smallWorks` document may share an id: the row edited is the one of the same collection.
        let sameRecord: (Project) -> Bool = { $0.id == project.id && $0.sourceCollection == project.sourceCollection }
        if let index = projects.firstIndex(where: sameRecord) {
            let previous = base ?? projects[index]
            startEdit(project, over: projects[index])
            projects[index] = project
            // Saves only this job, and only the fields changed from the copy it was edited from
            // (to the collection it was read from, `sourceCollection`).
            let result = await saveDataWithRetry(.updateWork(project, previous: previous), description: "updating \(project.isSmallWorksDocument ? "small works" : "project") \(project.siteName)")
            return await settleEdit(project, reachedTheServer: Self.reachedTheServer(result))
        } else if project.isSmallWorksDocument, let index = smallWorksDocuments.firstIndex(where: sameRecord) {
            // A small works document whose id a project also holds is listed from `smallWorksDocuments` only.
            let previous = base ?? smallWorksDocuments[index]
            startEdit(project, over: smallWorksDocuments[index])
            smallWorksDocuments[index] = project
            let result = await saveDataWithRetry(.updateWork(project, previous: previous), description: "updating small works \(project.siteName)")
            return await settleEdit(project, reachedTheServer: Self.reachedTheServer(result))
        }
        return false
    }

    /// Why `updateProject` answered no, for the person who pressed Save: the reason that was given, else the job is no longer
    /// on the list (deleted on another device), else no company was open to save it in.
    func editNotSavedMessage(_ project: Project) -> String {
        if let errorMessage { return errorMessage }
        let sameRecord: (Project) -> Bool = { $0.id == project.id && $0.sourceCollection == project.sourceCollection }
        return projects.contains(where: sameRecord) || smallWorksDocuments.contains(where: sameRecord)
            ? Self.companyNotLoadedMessage : RecordDeletedElsewhereError.message
    }

    private func startEdit(_ edit: Project, over row: Project) {
        var underway = editsUnderway[Self.jobKey(edit)] ?? JobEditsUnderway(stored: row)
        underway.start(edit, over: row)
        editsUnderway[Self.jobKey(edit)] = underway
    }

    /// A refused edit does not stay on the phone's list: the next save would compare with it, find nothing changed and
    /// say saved. A row that went (deleted elsewhere) or was replaced by a newer copy meanwhile is left as it is.
    private func settleEdit(_ edit: Project, reachedTheServer: Bool) async -> Bool {
        let key = Self.jobKey(edit)
        guard var underway = editsUnderway[key] else { return reachedTheServer }
        let back = underway.settle(edit, reachedTheServer: reachedTheServer)
        editsUnderway[key] = underway.waiting.isEmpty ? nil : underway
        guard let back else { return true }
        if let index = projects.firstIndex(of: edit) {
            projects[index] = back
        } else if let index = smallWorksDocuments.firstIndex(of: edit) {
            smallWorksDocuments[index] = back
        } else {
            return false
        }
        try? await persistenceService.saveProjectData(projects: projects, clients: clients)
        return false
    }

    /// A save answers nil when it was stored, else why it was not (`saveDataInternal`).
    nonisolated static func reachedTheServer(_ result: Result<String?, Error>) -> Bool {
        guard case .success(let refusal) = result else { return false }
        return refusal == nil
    }
    
    func deleteProject(_ project: Project) async {
        let projectName = project.siteName
        // Only this collection's row: a project and a small works document may share an id (`smallWorksList`).
        let isSmallWorks = project.isSmallWorksDocument
        // 1.37.1: a removal check (`confirmJobs`) never puts back a job deleted here, and the small works read
        // (`smallWorksDocuments`) loses it too, so `smallWorksBesideProjects` cannot bring it back.
        locallyDeletedJobKeys.insert(Self.jobKey(project))
        confirmedLiveJobs[Self.jobKey(project)] = nil
        projects.removeAll { $0.id == project.id && ($0.isSmallWorksDocument) == isSmallWorks }
        if isSmallWorks { smallWorksDocuments.removeAll { $0.id == project.id } }
        
        // Delete from Firebase if available
        if let firebaseBackend = firebaseBackend,
           firebaseBackend.isAuthenticated,
           let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId {
            _ = await DataPersistenceManager.shared.saveWithRetry(
                operation: {
                    // Delete from appropriate collection based on job type
                    if project.isSmallWorksDocument {
                        try await firebaseBackend.deleteSmallWorks(project, organizationId: organizationId)
                    } else {
                        try await firebaseBackend.deleteProject(project, organizationId: organizationId)
                    }
                },
                description: "deleting \(project.isSmallWorksDocument ? "small works" : "project") \(projectName)",
                onSuccess: { _ in
                    print("🔥🔥🔥 DEBUG: ✅ \(project.isSmallWorksDocument ? "Small Works" : "Project") \(projectName) deleted from Firebase")
                },
                onFailure: { error in
                    print("🔥🔥🔥 DEBUG: ❌ Failed to delete \(project.isSmallWorksDocument ? "small works" : "project") \(projectName) from Firebase: \(error.localizedDescription)")
                }
            )
        }
        
        // CRITICAL: Save state immediately
        _ = await saveDataWithRetry(.localOnly, description: "saving state after deleting \(project.isSmallWorksDocument ? "small works" : "project") \(projectName)")
    }
    
    func toggleProjectStatus(_ project: Project) async {
        let sameRecord: (Project) -> Bool = { $0.id == project.id && $0.sourceCollection == project.sourceCollection }
        if let index = projects.firstIndex(where: sameRecord) {
            let previous = projects[index]
            projects[index].isLive.toggle()
            // Writes only `isLive` (+ metadata) on this job.
            _ = await saveDataWithRetry(.updateWork(projects[index], previous: previous), description: "toggling project status for \(project.siteName)")
        } else if project.isSmallWorksDocument, let index = smallWorksDocuments.firstIndex(where: sameRecord) {
            let previous = smallWorksDocuments[index]
            smallWorksDocuments[index].isLive.toggle()
            _ = await saveDataWithRetry(.updateWork(smallWorksDocuments[index], previous: previous), description: "toggling small works status for \(project.siteName)")
        }
    }
    
    // MARK: - Client Operations
    
    /// Adds a client. Nil when it was saved, else why not: the client has then left this phone's list again and nobody is
    /// told, so the form keeps what was typed (owner, 26 Dec, point 1).
    func addClient(_ client: Client) async -> String? {
        print("🔥🔥🔥 DEBUG: addClient called with client: \(client.name)")
        print("🔥🔥🔥 DEBUG: Current clients count before adding: \(clients.count)")
        let epoch = organizationEpoch
        if !clients.contains(where: { $0.id == client.id }) { clients.append(client) }
        pendingCreateIds.insert(client.id)
        defer { pendingCreateIds.remove(client.id) }
        print("🔥🔥🔥 DEBUG: Current clients count after adding: \(clients.count)")
        
        let refusal: String?
        switch await saveDataWithRetry(.createClient(client), description: "adding client \(client.name)") {
        case .success(let answer):
            let reached = firebaseBackend?.isAuthenticated == true && firebaseBackend?.currentOrganization != nil
            refusal = answer ?? (reached ? nil : "Not saved: your company has not loaded yet. Please try again.")
        case .failure(let error):
            refusal = error.localizedDescription
        }
        // Another company opened meanwhile: its list and its people have nothing to do with this client.
        let sameCompany = epoch == organizationEpoch
        if let refusal {
            if sameCompany {
                clients.removeAll { $0.id == client.id }
                _ = await saveDataWithRetry(.localOnly, description: "saving state after client \(client.name) was not added")
            }
            return refusal
        }
        if sameCompany {
            await notificationService?.notifyClientCreated(
                clientId: client.id,
                clientName: client.name,
                createdBy: creatorDisplayNameForNotifications()
            )
        }
        return nil
    }
    
    /// Edit client: writes only what this person changed from `opened`, the client as the form opened it
    /// (`clientEditFields`), so a phone number somebody else added meanwhile stays. Nil when it was saved, else why not;
    /// `clients` then keeps the client as it was.
    func updateClient(_ client: Client, openedAs opened: Client) async -> String? {
        guard clients.contains(where: { $0.id == client.id }) else { return RecordDeletedElsewhereError.message }
        guard let edit = CanonicalBusinessEngine.clientEditFields(opened: opened, form: client) else {
            return CanonicalWriteUnavailableError(function: "clientEditFields").localizedDescription
        }
        // This save's own answer, never the shared `errorMessage`: a load that failed meanwhile sets that too.
        switch await saveDataWithRetry(.updateClient(client, openedAs: opened), description: "updating client \(client.name)") {
        case .success(let refusal):
            if let refusal { return refusal }
        case .failure(let error):
            return error.localizedDescription
        }
        // Over the client as it is now in the list, never over the older copy the form opened.
        if edit.changed, let index = clients.firstIndex(where: { $0.id == client.id }) {
            clients[index] = edit.applied(to: clients[index])
            _ = await saveDataWithRetry(.localOnly, description: "saving state after updating client \(client.name)")
        }
        return nil
    }
    
    /// RULEBOOK 1.158.0 §35 `canDeleteClient` for `person`, then the delete. Nil once the server confirmed it, else why
    /// the client was not deleted: the client is then still in `clients` (put back when the server refused, for example
    /// an admin here whose home company is another one), and nobody is told it is deleted.
    func deleteClient(_ client: Client, by person: AppUser?) async -> String? {
        let clientName = client.name
        guard CanonicalBusinessEngine.canDeleteClient(person?.permissionSubject) else {
            return "Only admins can delete a client."
        }
        let deleteOnServer: (Client) async throws -> Void
        if let serverClientDelete {
            deleteOnServer = serverClientDelete
        } else if let firebaseBackend,
                  firebaseBackend.isAuthenticated,
                  let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId {
            deleteOnServer = { try await firebaseBackend.deleteClient($0, organizationId: organizationId) }
        } else {
            return "\(clientName) was not deleted: your company has not loaded yet. Please try again."
        }

        let epoch = organizationEpoch
        let position = clients.firstIndex(where: { $0.id == client.id }) ?? clients.count
        let held = clients.first(where: { $0.id == client.id }) ?? client
        clients.removeAll { $0.id == client.id }

        let result = await DataPersistenceManager.shared.saveWithRetry(
            operation: {
                try await deleteOnServer(client)
            },
            description: "deleting client \(clientName)",
            onSuccess: { _ in
                print("🔥🔥🔥 DEBUG: ✅ Client \(clientName) deleted from Firebase")
            },
            onFailure: { error in
                print("🔥🔥🔥 DEBUG: ❌ Failed to delete client \(clientName) from Firebase: \(error.localizedDescription)")
            }
        )
        if case .failure(let error) = result {
            // The server still holds it. Never put into another company's list after a switch.
            if epoch == organizationEpoch, !clients.contains(where: { $0.id == client.id }) {
                clients.insert(held, at: min(position, clients.count))
            }
            return "\(clientName) was not deleted: \(error.localizedDescription)"
        }
        
        // CRITICAL: Save state immediately
        _ = await saveDataWithRetry(.localOnly, description: "saving state after deleting client \(clientName)")
        return nil
    }
    
    // MARK: - Computed Properties
    
    /// Every small works job, live or not — what web's Small works list shows (`loadSmallWorks` keeps inactive jobs;
    /// the list files them under Completed). It used to keep `isLive` jobs only, so a small works job switched off
    /// on web vanished from iOS (Projects never had that filter). Rows come from `projects`, plus a small works
    /// document whose id a project also holds (`ProjectWorksMerge.smallWorksList`). Pickers that need live jobs
    /// filter `isLive` themselves. Do not concatenate with `projects`.
    var smallWorks: [Project] {
        ProjectWorksMerge.smallWorksList(store: projects, smallWorksDocuments: smallWorksDocuments)
    }

    /// Stored job documents this device holds, for the Settings footer (`Projects N · Small works M`), so the
    /// counts can be compared with web at a glance.
    var jobDocumentCountsLine: String {
        let projectCount = projects.filter { !$0.isSmallWorksDocument }.count
        return "Projects \(projectCount) · Small works \(smallWorks.count)"
    }

    /// All loaded works for scheduling/warnings lookups (includes small works).
    var allWorks: [Project] { projects }
    
    var upcomingProjects: [Project] {
        projects.filter { $0.status == ProjectStatus.upcoming }
    }
    
    var activeProjects: [Project] {
        projects.filter { $0.status == ProjectStatus.active }
    }
    
    var completedProjects: [Project] {
        projects.filter { $0.status == ProjectStatus.completed }
    }
    
    var projectsByStatus: [ProjectStatus: [Project]] {
        Dictionary(grouping: projects, by: { $0.status })
    }
    
    var projectsByClient: [Client: [Project]] {
        Dictionary(grouping: projects, by: { $0.client })
    }
    
    // MARK: - Persistence
    
    /// Save data with retry logic - ensures data is never lost. Success carries `saveDataInternal`'s answer.
    private func saveDataWithRetry(_ changes: ProjectStoreChangeSet, description: String = "saving project data") async -> Result<String?, Error> {
        return await DataPersistenceManager.shared.saveWithRetry(
            operation: {
                try await self.saveDataInternal(changes)
            },
            description: description,
            onSuccess: { _ in
                print("🔥🔥🔥 DEBUG: ✅ Data persistence successful: \(description)")
            },
            onFailure: { error in
                print("🔥🔥🔥 DEBUG: ❌❌❌ CRITICAL: Data persistence failed after retries: \(description)")
                print("🔥🔥🔥 DEBUG: Error: \(error.localizedDescription)")
                // Data is still in memory, will retry on next operation
            }
        )
    }
    
    /// Local cache only — nothing is written to Firestore.
    private func saveData() async {
        _ = await saveDataWithRetry(.localOnly, description: "saving project data locally")
    }
    
    /// Writes the local cache, then only the records `changes` names (RULEBOOK §1 partial writes). The rest of
    /// the in-memory list is never re-saved: it may be a stale copy of what web has since edited or deleted.
    /// Nil when it was saved, else why a record was not.
    private func saveDataInternal(_ changes: ProjectStoreChangeSet) async throws -> String? {
        print("🔥🔥🔥 DEBUG: ProjectStore.saveData() — \(changes.works.count) job(s), \(changes.clients.count) client(s) changed")

        do {
            // Save to local storage
            try await persistenceService.saveProjectData(projects: projects, clients: clients)
            guard !changes.isEmpty else { return nil }

            #if DEBUG
            if let workWriteTestSeam, let item = changes.worksToSave(from: projects + smallWorksDocuments).first {
                return await workWriteTestSeam(item.work, item.previous)
            }
            #endif

            // CRITICAL: Wait for organization to load before saving to Firebase
            let organizationId = await DataPersistenceManager.shared.waitForOrganization(
                firebaseBackend: firebaseBackend,
                maxWaitSeconds: 15
            )

            guard let organizationId, let firebaseBackend else {
                print("🔥🔥🔥 DEBUG: ⚠️ Saved locally only (Firebase not available or organisation not loaded)")
                return changes.clients.contains(where: { $0.mode == .update }) || !changes.works.isEmpty ? Self.companyNotLoadedMessage : nil
            }

            // Verify and fix user document organizationId before saving
            if let userId = firebaseBackend.currentUser?.uid,
               let userEmail = firebaseBackend.currentUser?.email {
                let recovered = await firebaseBackend.recoverMissingOrganizationLink(userId: userId, userEmail: userEmail)
                if recovered {
                    await firebaseBackend.loadUserOrganization(userId: userId)
                }
            }
            await firebaseBackend.repairCurrentUserOrganizationAccess(organizationId: organizationId)

            var saveErrors: [String] = []
            var deletedElsewhere = false

            // `smallWorksDocuments` too: a small works document whose id a project holds is only there. Each change
            // names its collection, so the row saved is the one of that collection.
            for item in changes.worksToSave(from: projects + smallWorksDocuments) {
                let work = item.work
                do {
                    if work.isSmallWorksDocument {
                        // Small works have their own collection.
                        try await firebaseBackend.saveSmallWorks(work, organizationId: organizationId, mode: item.mode, previous: item.previous)
                    } else {
                        try await firebaseBackend.saveProject(work, organizationId: organizationId, mode: item.mode, previous: item.previous)
                    }
                } catch is RecordDeletedElsewhereError {
                    // Never re-created: drop the local row (that collection's only) and say why.
                    projects.removeAll { $0.id == work.id && $0.sourceCollection == work.sourceCollection }
                    smallWorksDocuments.removeAll { $0.id == work.id && $0.sourceCollection == work.sourceCollection }
                    deletedElsewhere = true
                } catch {
                    saveErrors.append("Error saving \(work.siteName): \(error.localizedDescription)")
                }
            }

            for item in changes.clientsToSave(from: clients) {
                do {
                    try await firebaseBackend.saveClient(item.client, organizationId: organizationId, mode: item.mode, previous: item.previous)
                } catch is RecordDeletedElsewhereError {
                    clients.removeAll { $0.id == item.client.id }
                    deletedElsewhere = true
                } catch {
                    saveErrors.append("Error saving client \(item.client.name): \(error.localizedDescription)")
                }
            }

            // Job types are not written here. `settings/jobTypes` is admins and managers only
            // (RULEBOOK §16); they are written only when Job Types Management edits them (`saveJobTypesCatalogue`).

            if deletedElsewhere {
                let refusal = RecordDeletedElsewhereError.message
                errorMessage = refusal
                try? await persistenceService.saveProjectData(projects: projects, clients: clients)
                return refusal
            }
            if !saveErrors.isEmpty {
                print("🔥🔥🔥 DEBUG: Some Firebase saves failed: \(saveErrors.joined(separator: "; "))")
                // Keep local state without forcing retry storms on partial/permission failures.
                // Said, never silent: the next server snapshot replaces the local edit (launch data audit #10).
                let refusal = "Not saved: \(saveErrors.joined(separator: "; ")). Check your connection and try again."
                errorMessage = refusal
                return refusal
            }
            return nil
        } catch {
            errorMessage = "Failed to save data: \(error.localizedDescription)"
            // Re-throw so retry logic can handle it
            throw error
        }
    }

    func clearAllData() async {
        projects.removeAll()
        smallWorksDocuments.removeAll()
        clients.removeAll()
        jobTypes.removeAll()
        await saveData()
    }
    
    // MARK: - Job Types Management
    
    func addJobType(_ jobType: String) {
        let trimmed = jobType.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        jobTypes.insert(trimmed)
        Task {
            await saveJobTypesCatalogue(added: [trimmed])
        }
    }
    
    /// Why this job type is not deleted (`jobTypeDeleteRefusal` against the jobs as they are now); nil when it can be. Nor is
    /// any while the jobs could not be read, for one of them may still have it, or in another company opened meanwhile.
    func jobTypeDeleteRefusal(_ jobType: String) async -> (title: String, message: String)? {
        let organizationId = firebaseBackend?.currentOrganization?.firestoreDocumentId
        guard let firebaseBackend,
              await !ReportReads.failed(
                  ReportReads.jobs(firebaseBackend: firebaseBackend, projectStore: self),
                  waitSeconds: FirestoreWriteAck.defaultTimeoutSeconds
              ),
              organizationIdsMatch(firebaseBackend.currentOrganization?.firestoreDocumentId, organizationId) else {
            return ("Job types", OfflinePolicy.onlineOnlyMessage)
        }
        return CanonicalBusinessEngine.jobTypeDeleteRefusal(jobType, onJobs: Array(jobTypesRecoveredFromWorks(projects)))
    }

    func removeJobType(_ jobType: String) {
        jobTypes.remove(jobType)
        Task {
            // RULEBOOK 1.9.0: a deliberate removal, so deleting the last job type is written (`jobTypesWriteFields`).
            await saveJobTypesCatalogue(removed: [jobType])
        }
    }

    /// Writes the job type list after an edit in Job Types Management (admins and managers, RULEBOOK §16).
    /// A settings document is online only (§2): offline, the edit stays on this device and is not queued.
    private func saveJobTypesCatalogue(added: [String] = [], removed: [String] = []) async {
        guard let firebaseBackend,
              firebaseBackend.isAuthenticated,
              let organizationId = firebaseBackend.currentOrganization?.firestoreDocumentId,
              !added.isEmpty || !removed.isEmpty else { return }
        guard firebaseBackend.userRole == .admin || firebaseBackend.userRole == .manager else {
            errorMessage = "Only admins and managers can change job types."
            return
        }
        do {
            try await firebaseBackend.saveJobTypes(organizationId: organizationId, added: added, removed: removed)
        } catch {
            errorMessage = "Job types were not saved: \(error.localizedDescription)"
            print("🔥🔥🔥 DEBUG: Error saving job types catalogue: \(error.localizedDescription)")
        }
    }

    private func jobTypesRecoveredFromWorks(_ works: [Project]) -> Set<String> {
        var names = Set<String>()
        for work in works {
            if let custom = work.customJobType?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
                names.insert(custom)
            }
            let typeName = work.jobType.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !typeName.isEmpty {
                names.insert(typeName)
            }
        }
        return names
    }
}
