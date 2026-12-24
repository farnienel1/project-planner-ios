//
//  OfflineTaskLocalStore.swift
//  Project Planner
//
//  Last-known tasks snapshot so the Home Tasks hub still opens offline.
//

import Foundation

@MainActor
final class OfflineTaskLocalStore {
    static let shared = OfflineTaskLocalStore()

    private let storageKeyPrefix = "offline_tasks_snapshot_v1"
    private let unconfirmedKeyPrefix = "offline_tasks_unconfirmed_v1"
    private let trackedKeyPrefix = "offline_tasks_unconfirmed_tracked_v1"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private init() {}

    func save(_ tasks: [ProjectTask], organizationId: String) {
        let orgId = organizationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !orgId.isEmpty else { return }
        do {
            let data = try encoder.encode(tasks)
            UserDefaults.standard.set(data, forKey: key(orgId))
        } catch {
            print("🔥🔥🔥 DEBUG: OfflineTaskLocalStore save failed: \(error.localizedDescription)")
        }
    }

    func load(organizationId: String) -> [ProjectTask] {
        let orgId = organizationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !orgId.isEmpty,
              let data = UserDefaults.standard.data(forKey: key(orgId)) else { return [] }
        do {
            return try decoder.decode([ProjectTask].self, from: data)
        } catch {
            print("🔥🔥🔥 DEBUG: OfflineTaskLocalStore load failed: \(error.localizedDescription)")
            return []
        }
    }

    func upsert(_ task: ProjectTask, organizationId: String) {
        var tasks = load(organizationId: organizationId)
        if let index = tasks.firstIndex(where: { $0.id == task.id }) {
            tasks[index] = task
        } else {
            tasks.insert(task, at: 0)
        }
        save(tasks, organizationId: organizationId)
    }

    func remove(taskId: UUID, organizationId: String) {
        var tasks = load(organizationId: organizationId)
        tasks.removeAll { $0.id == taskId }
        save(tasks, organizationId: organizationId)
    }

    // MARK: New tasks the server has not confirmed

    /// The new tasks made on this phone whose first save the server has not confirmed, whole, per company. Kept apart
    /// from the snapshot above, which every server answer replaces.
    func unconfirmedNewTasks(organizationId: String) -> [ProjectTask] {
        let orgId = organizationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !orgId.isEmpty,
              let data = UserDefaults.standard.data(forKey: unconfirmedKey(orgId)) else { return [] }
        return (try? decoder.decode([ProjectTask].self, from: data)) ?? []
    }

    func addUnconfirmedNewTask(_ task: ProjectTask, organizationId: String) {
        let others = unconfirmedNewTasks(organizationId: organizationId).filter { $0.id != task.id }
        saveUnconfirmed(others + [task], organizationId: organizationId)
    }

    /// Saved, seen on the server or deleted: these no longer wait for a first save.
    func forgetUnconfirmedNewTasks(_ ids: Set<UUID>, organizationId: String) {
        let known = unconfirmedNewTasks(organizationId: organizationId)
        let left = known.filter { !ids.contains($0.id) }
        guard left.count != known.count else { return }
        saveUnconfirmed(left, organizationId: organizationId)
    }

    /// Whether every task in this company's snapshot that is not listed above is one the server has held. False for a
    /// snapshot an older build kept, which may hold a new task that was never saved.
    func tracksUnconfirmedNewTasks(organizationId: String) -> Bool {
        UserDefaults.standard.bool(forKey: trackedKey(organizationId.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    func startTrackingUnconfirmedNewTasks(organizationId: String) {
        let orgId = organizationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !orgId.isEmpty, !tracksUnconfirmedNewTasks(organizationId: orgId) else { return }
        UserDefaults.standard.set(true, forKey: trackedKey(orgId))
    }

    private func saveUnconfirmed(_ tasks: [ProjectTask], organizationId: String) {
        let orgId = organizationId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !orgId.isEmpty else { return }
        do {
            UserDefaults.standard.set(try encoder.encode(tasks), forKey: unconfirmedKey(orgId))
        } catch {
            print("🔥🔥🔥 DEBUG: OfflineTaskLocalStore unconfirmed save failed: \(error.localizedDescription)")
        }
    }

    private func unconfirmedKey(_ organizationId: String) -> String {
        "\(unconfirmedKeyPrefix).\(organizationId)"
    }

    private func trackedKey(_ organizationId: String) -> String {
        "\(trackedKeyPrefix).\(organizationId)"
    }

    private func key(_ organizationId: String) -> String {
        "\(storageKeyPrefix).\(organizationId)"
    }
}
