//
//  Project_PlannerApp.swift
//  Project Planner
//
//  Created by Assistant on 29/09/2025.
//

import SwiftUI
import FirebaseAuth
import FirebaseCore
#if canImport(FirebaseMessaging)
import FirebaseMessaging
#endif
import UIKit
import UserNotifications

/// Notification payloads are `[AnyHashable: Any]`, which is not Sendable. The box only
/// carries the same dictionary onto the main queue.
private nonisolated struct NotificationUserInfoBox: @unchecked Sendable {
    let value: [AnyHashable: Any]
    nonisolated init(_ value: [AnyHashable: Any]) { self.value = value }
}

extension Notification.Name {
    /// Main-thread only. `userInfo["uid"]` is a non-empty String when signed in; absent when signed out.
    static let firebaseAuthUIDChanged = Notification.Name("app.firebaseAuthUIDChanged")
    /// Home's first frame is on screen. The launch logo stays up until this fires.
    static let plannerHomeDidDraw = Notification.Name("app.plannerHomeDidDraw")
}

/// Runs before any `@StateObject` on `App` — SwiftUI can construct those before `application(_:didFinishLaunchingWithOptions:)` returns.
/// **Xcode / plist:** follow `IOS_FIREBASE_XCODE_SETUP.md` in this folder so `GoogleService-Info.plist` is in the app bundle.
private enum FirebaseStartup {
    /// Xcode sometimes adds `GoogleService-Info 2.plist`; Firebase only auto-finds `GoogleService-Info.plist`.
    private static let googleServicePlistNames = ["GoogleService-Info", "GoogleService-Info 2"]

    @discardableResult
    static func configureIfNeeded() -> Bool {
        PlannerAppCheckProviderFactory.installIfNeeded()
        if FirebaseApp.app() != nil { return true }
        for name in googleServicePlistNames {
            if let path = Bundle.main.path(forResource: name, ofType: "plist"),
               let options = FirebaseOptions(contentsOfFile: path) {
                FirebaseApp.configure(options: options)
                print("🔥🔥🔥 DEBUG: Firebase configured from \(name).plist")
                let ok = FirebaseApp.app() != nil
                print("🔥🔥🔥 DEBUG: Firebase configureIfNeeded — defaultApp exists: \(ok)")
                return ok
            }
        }
        print("🔥🔥🔥 DEBUG: ⚠️ No GoogleService-Info plist in bundle (tried: \(googleServicePlistNames.joined(separator: ", "))). Add one with target membership, then clean build.")
        FirebaseApp.configure()
        let ok = FirebaseApp.app() != nil
        print("🔥🔥🔥 DEBUG: Firebase configureIfNeeded — defaultApp exists: \(ok)")
        return ok
    }
}

/// UIKit creates this on the main thread during launch and calls it synchronously.
/// This module's default isolation is MainActor. A MainActor delegate makes that call
/// hop back onto the main actor while already on the main thread, so the first frame
/// never arrives: white launch screen, then the system kills the app.
nonisolated final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Set by the root view once the session exists. A token Firebase gave before that (at launch, before sign-in) is
    /// replayed when the closure is set, so it is never dropped.
    var onPushToken: ((String) -> Void)? {
        didSet {
            if let token = latestPushToken, !token.isEmpty { onPushToken?(token) }
        }
    }
    /// The latest FCM token this device received (main queue only).
    private(set) var latestPushToken: String?
    var foregroundNotificationHandler: ((Bool, String?) -> UNNotificationPresentationOptions)?
    private var firebaseAuthStateHandle: AuthStateDidChangeListenerHandle?

    /// Runs before `didFinishLaunching` — configures Firebase before Messaging / Auth swizzler touches the default app (fixes I-COR000003 noise and bad first-frame auth).
    nonisolated func application(
        _ application: UIApplication,
        willFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        MainActor.assumeIsolated {
            _ = FirebaseStartup.configureIfNeeded()
            print("🔥🔥🔥 DEBUG: Firebase configured in willFinishLaunching (defaultApp: \(FirebaseApp.app() != nil))")
        }
        return true
    }

    nonisolated func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        MainActor.assumeIsolated {
            _ = FirebaseStartup.configureIfNeeded()
            print("🔥🔥🔥 DEBUG: Firebase ready in didFinishLaunching (defaultApp: \(FirebaseApp.app() != nil))")
        }

        firebaseAuthStateHandle = installAuthUIDNotifications()
        // RULEBOOK 1.83.0 §31: no certificate zip is left in the temporary folder from an earlier run.
        DispatchQueue.global(qos: .utility).async { OrgComplianceZipFiles.removeAll() }

        UNUserNotificationCenter.current().delegate = self
        requestRemoteNotificationRegistration(application: application)
#if canImport(FirebaseMessaging)
        Messaging.messaging().delegate = self
#endif
        return true
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let info = notification.request.content.userInfo
        let type = (info[NotificationDeepLink.typeKey] as? String) ?? (info["type"] as? String)
        let isRemote = notification.request.trigger is UNPushNotificationTrigger
        if type == AppNotification.NotificationType.timesheetSubmissionReminder.rawValue {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: .timesheetSubmissionNoticeFired, object: nil)
            }
        }
        let handler = foregroundNotificationHandler
        DispatchQueue.main.async {
            let options = MainActor.assumeIsolated {
                handler?(isRemote, type) ?? (isRemote ? [] : [.banner, .sound, .list])
            }
            completionHandler(options)
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = NotificationUserInfoBox(response.notification.request.content.userInfo)
        let type = response.notification.request.content.userInfo[NotificationDeepLink.typeKey] as? String
            // RULEBOOK 1.16.0 `pushPayloadFields`: a server push names the type under `type`.
            ?? response.notification.request.content.userInfo["type"] as? String
        DispatchQueue.main.async {
            // RULEBOOK 1.86.0 "Not synced": a local notification about this phone's queue opens that page, never a
            // deep link (it is not an inbox row).
            if type == OfflineSyncResultNotification.type {
                // A cold launch from the tap: the banner opens the page once it appears (`pendingOpen`).
                OfflineSyncResultNotification.pendingOpen = true
                NotificationCenter.default.post(name: .openOfflineSyncResults, object: nil)
                return
            }
            if type == AppNotification.NotificationType.timesheetSubmissionReminder.rawValue {
                NotificationCenter.default.post(name: .timesheetSubmissionNoticeFired, object: nil)
            }
            // Kept until the main screen and the person's own profile are there (`ContentView.openWaitingNotificationTap`).
            NotificationDeepLink.waitingTap = (
                FirebaseApp.app() == nil ? nil : Auth.auth().currentUser?.uid,
                NotificationDeepLink.userInfo(from: info.value)
            )
            NotificationCenter.default.post(name: .notificationTapWaiting, object: nil)
        }
        completionHandler()
    }

    nonisolated func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
#if canImport(FirebaseMessaging)
        Messaging.messaging().apnsToken = deviceToken
#endif
        print("🔥🔥🔥 DEBUG: [PUSH] APNs registration succeeded")
        Task { @MainActor in
            PushRegistrationStatus.shared.recordAPNsRegistered()
        }
    }

    /// APNs refused to register this device (no push entitlement in the build, simulator without a network, …).
    /// Without this nothing reached the log and the phone simply never got a token.
    nonisolated func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        let message = error.localizedDescription
        print("🔥🔥🔥 DEBUG: [PUSH] APNs registration FAILED: \(message)")
        NSLog("PUSH_APNS_REGISTRATION_FAILED %@", message as NSString)
        Task { @MainActor in
            PushRegistrationStatus.shared.recordAPNsFailure(message)
        }
    }

    nonisolated func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
#if canImport(FirebaseMessaging)
        Messaging.messaging().appDidReceiveMessage(userInfo)
#endif
        completionHandler(.newData)
    }

    /// Does not prompt. The signed-in shell asks when status is still not determined.
    /// A request from launch is easy to drop, and the Settings toggle is not this status.
    nonisolated private func requestRemoteNotificationRegistration(application: UIApplication) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                DispatchQueue.main.async {
                    application.registerForRemoteNotifications()
                }
            case .notDetermined, .denied:
                break
            @unknown default:
                break
            }
        }
    }
}

#if canImport(FirebaseMessaging)
extension AppDelegate: MessagingDelegate {
    nonisolated func messaging(_ messaging: Messaging, didReceiveRegistrationToken fcmToken: String?) {
        guard let token = fcmToken, !token.isEmpty else {
            print("🔥🔥🔥 DEBUG: [PUSH] FCM gave no token")
            return
        }
        print("🔥🔥🔥 DEBUG: [PUSH] Received FCM token \(PushRegistrationStatus.tokenSuffix(token))")
        Task { @MainActor in
            PushRegistrationStatus.shared.recordFCMToken(token)
            self.latestPushToken = token
            self.onPushToken?(token)
        }
    }
}
#endif

/// Firebase calls this off the main actor. A closure formed on the main actor crashes there.
private nonisolated func installAuthUIDNotifications() -> AuthStateDidChangeListenerHandle {
    Auth.auth().addStateDidChangeListener { _, user in
        let uid = user?.uid
        // RULEBOOK 1.84.0 §32: a crash report kept on the device is sent once someone is signed in (background task).
        if uid != nil { ClientErrorReporter.sendPendingUncaughtInBackground() }
        DispatchQueue.main.async {
            if let uid, !uid.isEmpty {
                NotificationCenter.default.post(name: .firebaseAuthUIDChanged, object: nil, userInfo: ["uid": uid])
            } else {
                #if DEBUG
                if UITestingMode.isEnabled, UITestingMode.autoLoginRole != nil { return }
                #endif
                NotificationCenter.default.post(name: .firebaseAuthUIDChanged, object: nil, userInfo: [:])
            }
        }
    }
}

/// Working launch shell. Do not replace this with a key-and-visible call, a splash, or a scene-phase gate.
/// Those three each left a white window after Home had already appeared.
/// Only the window that already has a root controller is brought forward. Empty windows are left alone.
/// UIWindow appearance proxies are not used. Do not set a color scheme on this WindowGroup.
/// scripts/verify-launch-shell.sh fails the Xcode build if this shell is replaced.
enum LaunchWindowReveal {
    private static var didReveal = false

    @MainActor
    static func revealIfNeeded() {
        revealIfNeeded(attempt: 0)
    }

    /// The first layout turn can run before the window has a root controller.
    /// Latching then left a white screen until the process was killed.
    @MainActor
    private static func revealIfNeeded(attempt: Int) {
        guard !didReveal else { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        var revealed = false
        for scene in scenes {
            print("🔥🔥🔥 DEBUG: PP_LAUNCH_WINDOWS total=\(scene.windows.count)")
            for window in scene.windows {
                let rooted = window.rootViewController != nil
                print("🔥🔥🔥 DEBUG: PP_LAUNCH_WIN key=\(window.isKeyWindow) hidden=\(window.isHidden) rooted=\(rooted) \(Int(window.bounds.width))x\(Int(window.bounds.height))")
            }
            let rooted = scene.windows.filter { $0.rootViewController != nil }
            guard let host = rooted.first(where: \.isKeyWindow) ?? rooted.first else { continue }
            host.isHidden = false
            // Dynamic so the window behind sheets is not a light flash in dark mode.
            host.backgroundColor = UIColor { traits in
                traits.userInterfaceStyle == .dark
                    ? UIColor(red: 0.071, green: 0.078, blue: 0.102, alpha: 1)
                    : UIColor(red: 0.969, green: 0.973, blue: 0.980, alpha: 1)
            }
            if !host.isKeyWindow {
                host.makeKey()
            }
            revealed = true
        }
        if revealed {
            didReveal = true
            return
        }
        guard attempt < 8 else { return }
        DispatchQueue.main.async {
            revealIfNeeded(attempt: attempt + 1)
        }
    }
}

@main
struct Project_PlannerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    @StateObject private var firebaseBackend: FirebaseBackend
    @StateObject private var smartCache: SmartCacheService
    @StateObject private var projectStore: ProjectStore
    @StateObject private var operativeStore: OperativeStore
    @StateObject private var bookingStore: BookingStore
    @StateObject private var managerScheduleStore: ManagerScheduleStore
    @StateObject private var userStore: UserStore
    @StateObject private var taskStore: ProjectTaskStore
    @StateObject private var holidayStore: HolidayStore
    @StateObject private var subcontractorStore: SubcontractorStore
    @StateObject private var appSettings: AppSettingsStore
    @StateObject private var notificationService: NotificationService
    @ObservedObject private var appLock = AppLockService.shared

    init() {
        _ = FirebaseStartup.configureIfNeeded()
        // RULEBOOK 1.84.0 §32: anonymous error reports (an uncaught exception is sent on the next launch).
        ClientErrorReporter.install()
        let proxyEnabled = Bundle.main.object(forInfoDictionaryKey: "FirebaseAppDelegateProxyEnabled") as? Bool
        print("🔥🔥🔥 DEBUG: FirebaseAppDelegateProxyEnabled = \(proxyEnabled?.description ?? "nil")")
        print("🔥🔥🔥 DEBUG: PP_LAUNCH_BUILD key-host")
        // Do not touch UIWindow here. Doing it before the scene exists leaves a black window
        // and the log line "Ignoring activation message because no connection exists".
        let backend = FirebaseBackend()
        let users = UserStore()
        let projects = ProjectStore()
        let operatives = OperativeStore()
        let settings = AppSettingsStore()
        _firebaseBackend = StateObject(wrappedValue: backend)
        _smartCache = StateObject(wrappedValue: SmartCacheService())
        _projectStore = StateObject(wrappedValue: projects)
        _operativeStore = StateObject(wrappedValue: operatives)
        _bookingStore = StateObject(wrappedValue: BookingStore())
        _managerScheduleStore = StateObject(wrappedValue: ManagerScheduleStore())
        _userStore = StateObject(wrappedValue: users)
        _appSettings = StateObject(wrappedValue: settings)
        backend.installLaunchSession(into: users)
        #if DEBUG
        UITestingMode.apply(
            backend: backend,
            userStore: users,
            projectStore: projects,
            operativeStore: operatives,
            appSettings: settings
        )
        #endif
        _taskStore = StateObject(wrappedValue: ProjectTaskStore())
        _holidayStore = StateObject(wrappedValue: HolidayStore())
        _subcontractorStore = StateObject(wrappedValue: SubcontractorStore())
        _notificationService = StateObject(wrappedValue: NotificationService())
    }

    var body: some Scene {
        WindowGroup {
            GeometryReader { proxy in
                ProjectPlannerRootView(appDelegate: appDelegate)
                    .environmentObject(firebaseBackend)
                    .environmentObject(smartCache)
                    .environmentObject(projectStore)
                    .environmentObject(operativeStore)
                    .environmentObject(bookingStore)
                    .environmentObject(managerScheduleStore)
                    .environmentObject(userStore)
                    .environmentObject(taskStore)
                    .environmentObject(holidayStore)
                    .environmentObject(subcontractorStore)
                    .environmentObject(appSettings)
                    .environmentObject(notificationService)
                    .environmentObject(appLock)
                    .frame(width: proxy.size.width, height: proxy.size.height)
            }
            .ignoresSafeArea()
            .onAppear {
                DispatchQueue.main.async {
                    LaunchWindowReveal.revealIfNeeded()
                }
            }
            .onChange(of: appSettings.settings.theme) { _, theme in
                theme.applyToKeyWindows()
            }
        }
    }
}
