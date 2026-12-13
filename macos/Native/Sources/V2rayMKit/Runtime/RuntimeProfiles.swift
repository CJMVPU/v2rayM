import Foundation
import V2rayMApplication
import V2rayMDomain

extension NativeRuntimeHost {
    @discardableResult public func saveProfile(id: String, original: SettingsValue, edited: SettingsValue) async throws -> SettingsValue {
        try await mutate("editProfile") {
            guard let running = serving, !original.matchesIgnoringCity(edited) else {
                return try await store.updateProfile(id: id, original: original, edited: edited)
            }
            let before = try await store.configurationSnapshot()
            let updated = try await store.updateProfile(id: id, original: original, edited: edited, commit: false)
            guard before.original(id) != updated else { return updated }
            let after = before.replacingProfile(id, with: updated)
            var saved = updated
            try await applyProfileChange(before: before, after: after, next: running.id) {
                saved = try await store.updateProfile(id: id, original: original, edited: edited)
            }
            return saved
        }
    }

    /// Start the complete candidate graph before touching persistent profiles or managed files.
    /// A conflict, cancellation, or failed replacement restores the previously serving graph.
    @discardableResult
    func applyProfileChange(before: XrayConfigurationSnapshot, after: XrayConfigurationSnapshot,
                                    next: String?, commit: () async throws -> Void) async throws -> Bool {
        guard let running = serving else { try await commit(); return false }
        let now = Date()
        let hasIPv6 = running.tun && Self.hasGlobalIPv6()
        func generated(_ snapshot: XrayConfigurationSnapshot, id: String) throws -> [SettingsValue] {
            var result = [try snapshot.generate(nodeID: id, metricsPort: nil, tunnelInterface: running.tun ? "utun0" : nil,
                                                hasGlobalIPv6: hasIPv6, at: now)]
            if let node = snapshot.nodesByID[id], let port = Self.prePort(for: node) {
                result.append(try snapshot.generate(nodeID: id, metricsPort: nil, at: now, preSocksPort: port))
            }
            return result
        }
        if let next {
            let candidate = try generated(after, id: next)
            if next == running.id, try generated(before, id: next) == candidate {
                try await commit()
                serving?.name = after.nodesByID[next]?["remarks"].text ?? running.name
                return false
            }
        }
        return try await ServingProfileReplacement.apply(next: next, disconnect: { try await self.disconnect() },
            launch: { id in try await self.launchSelected(id: id, snapshot: after) }, commit: commit,
            restorePrevious: { try await self.launchSelected(id: running.id, snapshot: before) })
    }

    func removeProfiles(_ requested: [String], subscription: String? = nil) async throws -> ProfileRemovalResult {
        try await mutate("deleteProfiles") {
            let ids = try await store.removalIDs(requested, subscription: subscription)
            let wasServing = serving != nil
            let restart = try await applyRemoval(ids, subscription: subscription)
            return ProfileRemovalResult(deleted: ids.count, coreRestarted: restart, stoppedServing: wasServing && serving == nil)
        }
    }

    private func applyRemoval(_ ids: [String], subscription: String? = nil) async throws -> Bool {
        guard !ids.isEmpty || subscription != nil else { return false }
        let before = try await store.configurationSnapshot()
        let after = try before.removingProfiles(Set(ids), subscription: subscription)
        var next = serving?.id
        if let current = next, after.nodesByID[current] == nil {
            let selected = before.configuration.settings["IndexId"].text
            let fallback = after.nodesByID[selected] == nil ? after.configuration.nodes.first?["indexId"].text : selected
            next = subscription == nil ? fallback : nil
        }
        let restart = try await applyProfileChange(before: before, after: after, next: next) {
            try await store.commitProfileRemoval(ids, subscription: subscription)
        }
        try await store.finishProfileRemoval()
        return restart
    }

    public func profiles(group: String?, search: String?, includeStatistics: Bool = true) async throws -> [Profile] {
        try requireActive()
        return try await store.profileCatalog(group: group, includeStatistics: includeStatistics, search: search)
    }

    public func selectProfile(_ id: String, connect: Bool) async throws {
        try await mutate("select") {
            if !connect, serving != nil { throw ClientFailure("core_selection_requires_stop") }
            let node = try await store.profileDocument(id: id)
            let old = try await store.readSettings()
            var updated = old
            updated["IndexId"] = node["indexId"]
            try await changeSettings(from: old, to: updated, connect: connect)
        }
    }

    @discardableResult public func importProfiles(_ content: String, group: String?, isSubscription: Bool) async throws -> Int {
        return try await mutate("importProfiles") { try await store.importProfiles(content: content, groupID: group, isSubscription: isSubscription) }
    }

    public func exportProfiles(_ options: SettingsValue) async throws -> [SettingsValue] {
        return try await mutate("exportProfiles") { try await store.exportProfiles(options, metricsPort: Self.freeLoopbackPort()) }
    }

    @discardableResult public func deleteProfiles(_ ids: [String]) async throws -> ProfileRemovalResult {
        return try await removeProfiles(ids)
    }

    public func copyProfiles(_ ids: [String]) async throws {
        try await mutate("copyProfiles") { try await store.copyProfiles(ids) }
    }

    public func moveProfiles(_ ids: [String], to group: String) async throws {
        try await mutate("moveProfiles") {
            guard let running = serving else { return try await store.moveProfiles(ids, group: group) }
            let before = try await store.configurationSnapshot()
            let after = before.movingProfiles(Set(ids), to: group)
            try await applyProfileChange(before: before, after: after, next: running.id) {
                try await store.moveProfiles(ids, group: group)
            }
        }
    }

    public func selectGroup(_ id: String) async throws {
        try await mutate("selectGroup") { try await store.selectGroup(id) }
    }

    public func moveProfile(_ id: String, direction: String, position: Int) async throws {
        try await mutate("moveProfile") { try await store.moveProfile(id: id, direction: direction, position: position) }
    }

    public func sortProfiles(group: String?, column: String, ascending: Bool) async throws {
        try await mutate("sortProfiles") { try await store.sortProfiles(group: group, column: column, ascending: ascending) }
    }

    @discardableResult public func cleanProfiles(group: String?, duplicates: Bool) async throws -> Int {
        return try await mutate("cleanProfiles") {
            let ids = try await store.maintenanceRemovalIDs(group: group, duplicates: duplicates, serving: serving?.id)
            _ = try await applyRemoval(ids)
            return ids.count
        }
    }

    @discardableResult public func generateGroups(subscription: String, regions: Bool) async throws -> SettingsValue {
        return try await mutate("generateGroups") { try await store.generateGroups(subscription: subscription, regions: regions) }
    }
}
