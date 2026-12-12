//
//  PersistenceService.swift
//  Project Planner
//
//  Created by Assistant on 29/09/2025.
//

import Foundation

final class PersistenceService: @unchecked Sendable {
    private let userDefaults = UserDefaults.standard
    private let currentUserIdLock = NSLock()
    private var _currentUserId: String?
    
    // MARK: - Keys
    
    private enum Keys: @unchecked Sendable {
        static let projects = "projects"
        static let clients = "clients"
        static let operatives = "operatives"
        static let managers = "managers"
        static let bookings = "bookings"
        static let appSettings = "app_settings"
    }
    
    // MARK: - User Management
    
    func setCurrentUser(_ userId: String?) {
        currentUserIdLock.lock()
        defer { currentUserIdLock.unlock() }
        _currentUserId = userId
    }
    
    private func getUserSpecificKey(_ baseKey: String) -> String {
        // Thread-safe access to currentUserId
        let userId: String? = {
            currentUserIdLock.lock()
            defer { currentUserIdLock.unlock() }
            return _currentUserId
        }()
        
        let organizationId = (userDefaults.string(forKey: "cached_organizationId") ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard let userId = userId, !userId.isEmpty else {
            return organizationId.isEmpty ? baseKey : "\(organizationId)_\(baseKey)"
        }
        if organizationId.isEmpty {
            return "\(userId)_\(baseKey)"
        }
        return "\(userId)_\(organizationId)_\(baseKey)"
    }

    /// The key for organisation data (jobs, clients, operatives, managers, bookings): the signed-in person AND the
    /// open organisation, or nil. AGENTS.md rule 2: never read another company's (or nobody's) saved copy. Before
    /// 12 Dec a missing person or organisation fell back to `<org>_projects`, `<user>_projects` or the global
    /// `projects` blob, so straight after a sign-in the iPhone showed an old job list (owner report 12 Dec:
    /// 6 of 9 projects, none active, until the app was closed).
    static func organizationScopedKey(_ baseKey: String, userId: String?, organizationId: String?) -> String? {
        let user = (userId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let org = (organizationId ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !user.isEmpty, !org.isEmpty else { return nil }
        return "\(user)_\(org)_\(baseKey)"
    }

    private func organizationKey(_ baseKey: String) -> String? {
        let userId: String? = {
            currentUserIdLock.lock()
            defer { currentUserIdLock.unlock() }
            return _currentUserId
        }()
        return Self.organizationScopedKey(
            baseKey,
            userId: userId,
            organizationId: userDefaults.string(forKey: "cached_organizationId")
        )
    }
    
    // MARK: - Project Data
    
    func saveProjectData(projects: [Project], clients: [Client]) async throws {
        guard let projectsKey = organizationKey(Keys.projects),
              let clientsKey = organizationKey(Keys.clients) else { return }
        
        try await withCheckedThrowingContinuation { continuation in
            Task.detached(priority: .userInitiated) { [userDefaults] in
                do {
                    let projectsData = try JSONEncoder().encode(projects)
                    let clientsData = try JSONEncoder().encode(clients)
                    
                    // UserDefaults is thread-safe, no need for MainActor
                    userDefaults.set(projectsData, forKey: projectsKey)
                    userDefaults.set(clientsData, forKey: clientsKey)
                    
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    
    func loadProjectData() async throws -> (projects: [Project], clients: [Client]) {
        // Only this person's copy for the open organisation; never a legacy, global or other-company blob.
        guard let projectsKey = organizationKey(Keys.projects),
              let clientsKey = organizationKey(Keys.clients) else { return ([], []) }

        return try await withCheckedThrowingContinuation { continuation in
            Task.detached(priority: .userInitiated) { [userDefaults, projectsKey, clientsKey] in
                do {
                    var projects: [Project] = []
                    var clients: [Client] = []
                    // UserDefaults is thread-safe, no need for MainActor
                    if let projectsData = userDefaults.data(forKey: projectsKey) {
                        projects = try JSONDecoder().decode([Project].self, from: projectsData)
                    }
                    if let clientsData = userDefaults.data(forKey: clientsKey) {
                        clients = try JSONDecoder().decode([Client].self, from: clientsData)
                    }
                    continuation.resume(returning: (projects, clients))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Operative Data
    
    func saveOperativeData(operatives: [Operative], managers: [Manager]) async throws {
        guard let operativesKey = organizationKey(Keys.operatives),
              let managersKey = organizationKey(Keys.managers) else { return }
        
        try await withCheckedThrowingContinuation { continuation in
            Task.detached(priority: .userInitiated) { [userDefaults] in
                do {
                    let operativesData = try JSONEncoder().encode(operatives)
                    let managersData = try JSONEncoder().encode(managers)
                    
                    // UserDefaults is thread-safe, no need for MainActor
                    userDefaults.set(operativesData, forKey: operativesKey)
                    userDefaults.set(managersData, forKey: managersKey)
                    
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    
    func loadOperativeData() async throws -> (operatives: [Operative], managers: [Manager]) {
        guard let operativesKey = organizationKey(Keys.operatives),
              let managersKey = organizationKey(Keys.managers) else { return ([], []) }
        
        return try await withCheckedThrowingContinuation { continuation in
            Task.detached(priority: .userInitiated) { [userDefaults] in
                do {
                    var operatives: [Operative] = []
                    var managers: [Manager] = []
                    
                    // UserDefaults is thread-safe, no need for MainActor
                    if let operativesData = userDefaults.data(forKey: operativesKey) {
                        operatives = try JSONDecoder().decode([Operative].self, from: operativesData)
                    }
                    
                    if let managersData = userDefaults.data(forKey: managersKey) {
                        managers = try JSONDecoder().decode([Manager].self, from: managersData)
                    }
                    
                    continuation.resume(returning: (operatives, managers))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    
    // MARK: - Booking Data
    
    func saveBookingData(bookings: [Booking]) async throws {
        guard let key = organizationKey(Keys.bookings) else { return }
        
        try await withCheckedThrowingContinuation { continuation in
            Task.detached(priority: .userInitiated) { [userDefaults] in
                do {
                    let bookingsData = try JSONEncoder().encode(bookings)
                    // UserDefaults is thread-safe, no need for MainActor
                    userDefaults.set(bookingsData, forKey: key)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    
    func loadBookingData() async throws -> [Booking] {
        guard let key = organizationKey(Keys.bookings) else { return [] }
        
        return try await withCheckedThrowingContinuation { continuation in
            Task.detached(priority: .userInitiated) { [userDefaults] in
                do {
                    var bookings: [Booking] = []
                    
                    // UserDefaults is thread-safe, no need for MainActor
                    if let bookingsData = userDefaults.data(forKey: key) {
                        bookings = try JSONDecoder().decode([Booking].self, from: bookingsData)
                        Booking.registerStoredOperativeKeys(bookings)
                    }
                    
                    continuation.resume(returning: bookings)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    
    // MARK: - App Settings
    
    func saveAppSettings(_ settings: AppSettings) async throws {
        let key = getUserSpecificKey(Keys.appSettings)
        
        // Pass settings to detached task - AppSettings is now fully nonisolated
        try await withCheckedThrowingContinuation { continuation in
            Task.detached(priority: .userInitiated) { [userDefaults, settings] in
                do {
                    // Encode in detached task (nonisolated context) - AppSettings.init and encode are nonisolated
                    let settingsData = try JSONEncoder().encode(settings)
                    // UserDefaults is thread-safe, no need for MainActor
                    userDefaults.set(settingsData, forKey: key)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
    
    func loadAppSettings() async throws -> AppSettings {
        let key = getUserSpecificKey(Keys.appSettings)
        
        return try await withCheckedThrowingContinuation { continuation in
            Task.detached(priority: .userInitiated) { [userDefaults] in
                // UserDefaults is thread-safe, no need for MainActor
                if let settingsData = userDefaults.data(forKey: key) {
                    do {
                        // Decode in detached task (nonisolated context)
                        let settings = try JSONDecoder().decode(AppSettings.self, from: settingsData)
                        continuation.resume(returning: settings)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                } else {
                    // Create default settings in nonisolated context
                    let defaultSettings = AppSettings()
                    continuation.resume(returning: defaultSettings)
                }
            }
        }
    }
    
    // MARK: - Clear All Data
    
    func clearAllData() async {
        let keys = [Keys.projects, Keys.clients, Keys.operatives, Keys.managers, Keys.bookings, Keys.appSettings]
        let userKeys = keys.map { getUserSpecificKey($0) }
        
        await withCheckedContinuation { continuation in
            Task.detached(priority: .userInitiated) { [userDefaults] in
                // UserDefaults is thread-safe, no need for MainActor
                userKeys.forEach { userDefaults.removeObject(forKey: $0) }
                continuation.resume()
            }
        }
    }
    
    // MARK: - Clear All User Data (for sign out)
    
    func clearUserData(for userId: String) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .background).async {
                let keys = [Keys.projects, Keys.clients, Keys.operatives, Keys.managers, Keys.bookings, Keys.appSettings]
                keys.forEach { self.userDefaults.removeObject(forKey: "\(userId)_\($0)") }
                continuation.resume()
            }
        }
    }
}
