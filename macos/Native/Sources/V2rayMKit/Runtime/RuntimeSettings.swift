import Foundation
import V2rayMApplication
import V2rayMDomain

extension NativeRuntimeHost {
    /// Keep a reversible snapshot until both persistence and the serving core acknowledge the edit.
    private func applyRuntimeEdit<T>(table: ConfigurationTable? = nil, affectsCore: Bool = true,
                                  _ edit: () async throws -> T) async throws -> T {
        try await mutate("settings") {
            let running = serving
            let at = Date()
            func generated() async throws -> SettingsValue? {
                guard let running, affectsCore else { return nil }
                let node = try await store.profileDocument(id: running.id)
                let prePort = Self.prePort(for: node)
                return try await store.generateXrayConfiguration(nodeID: running.id, metricsPort: nil,
                    tunnelInterface: running.tun ? "utun0" : nil, hasGlobalIPv6: running.tun && Self.hasGlobalIPv6(), at: at, preSocksPort: prePort)
            }
            let before = try await generated()
            var disconnected = false
            try await store.beginEdit(table: table)
            do {
                let result = try await edit()
                if let running, let before {
                    do {
                        let after = try await generated()
                        if let after, before != after {
                            try XrayInbound.checkNewListeners(before: before["inbounds"].items, after: after["inbounds"].items)
                            try await disconnect()
                            disconnected = true
                            try await launchSelected(id: running.id)
                        }
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        throw ClientFailure("settings_core_apply_failed", "无法应用新设置：" + error.localizedDescription)
                    }
                }
                let committed = try await store.readSettings()
                if let sampler = trafficSampler {
                    let gui = committed["GuiItem"]
                    await sampler.setStatistics(gui["EnableStatistics"].flag)
                }
                try await store.finishEdit()
                await refreshHealthEndpoint(committed)
                return result
            } catch {
                let cause = error
                do {
                    try await Task {
                        try await self.store.recoverEdit()
                        if let running, disconnected {
                            try await self.disconnect()
                            try await self.launchSelected(id: running.id)
                        }
                    }.value
                } catch let rollback {
                    throw ClientFailure((cause as? ClientFailure)?.code ?? (rollback as? ClientFailure)?.code ?? "runtime_cleanup_failed",
                                        cause.localizedDescription + " · " + rollback.localizedDescription)
                }
                throw cause
            }
        }
    }

    public func settings() async throws -> SettingsValue {
        try requireActive()
        return try await NativeSettings.view(store.readSettings(), options: store.builtin("settings-options"))
    }

    public func settingsSection(_ section: NativeSettingsSection) async throws -> SettingsValue {
        try requireActive()
        return try await NativeSettings.section(section.rawValue, from: store.readSettings())
    }

    public func saveSettings(_ section: NativeSettingsSection, _ input: SettingsValue) async throws {
        try await applyRuntimeEdit(affectsCore: section != .webDAV) {
            let original = try await store.readSettings()
            let updated = try await NativeSettings.applying(input, section: section.rawValue, to: original, options: store.builtin("settings-options"))
            if updated != original { try await store.writeSettings(updated) }
        }
    }

    public func editorResource(_ resource: NativeEditorResource) async throws -> SettingsValue {
        try requireActive()
        return try await store.builtin(resource.rawValue)
    }

    public func configurationProfiles(_ kind: CoreConfigurationProfile) async throws -> SettingsValue {
        try requireActive()
        return .array(try await store.coreConfigurationProfiles(kind))
    }

    public func saveConfigurationProfile(_ kind: CoreConfigurationProfile, _ input: SettingsValue) async throws {
        try await applyRuntimeEdit(table: kind.table) { try await store.saveCoreConfigurationProfile(kind, input: input) }
    }

    public func routeDocuments() async throws -> SettingsValue {
        try requireActive()
        return .array(try await store.routeDocuments())
    }

    public func routingRules(id: String) async throws -> SettingsValue {
        try requireActive()
        return .array(try await store.routingRules(id: id))
    }

    @discardableResult public func saveRoute(id: String?, _ input: SettingsValue) async throws -> String {
        return try await applyRuntimeEdit(table: .routes) { try await store.saveRoute(input, id: id) }
    }

    public func activateRoute(_ id: String) async throws {
        try await applyRuntimeEdit(table: .routes) { try await store.selectRoute(id, delete: false) }
    }

    public func deleteRoute(_ id: String) async throws {
        try await applyRuntimeEdit(table: .routes) { try await store.selectRoute(id, delete: true) }
    }

    public func editRules(_ id: String, _ edit: RoutingRuleEdit) async throws {
        try await applyRuntimeEdit(table: .routes) { try await store.editRules(id, edit: edit) }
    }

    public func importRoutes() async throws {
        try await applyRuntimeEdit(table: .routes) {
            let base = try await store.regionSnapshot()
            let required = try await store.statusSettings()["CheckUpdateItem"]["UpdateViaProxy"].flag
            let stager = try await store.presetStager(proxyEndpoints: ruleEndpoints(required))
            let plan = try await stager.routes(source: base.routeURL.text, base: base, explicitImport: true)
            try Task.checkCancellation()
            try await store.importRoutes(plan)
        }
    }

    public func importRules(_ id: String, content: String?, append: Bool) async throws {
        try await applyRuntimeEdit(table: .routes) {
            let text: String
            if let content {
                text = content
            } else {
                let address = try await store.routingSource(id: id)
                guard let url = URL(string: address), ["https", "http"].contains(url.scheme?.lowercased()), url.host != nil else {
                    throw ClientFailure("routing_url_invalid")
                }
                do { text = try await SubscriptionDownload.download(URLRequest(url: url), proxyEndpoints: serving?.endpoints) }
                catch { try Task.checkCancellation(); throw ClientFailure("routing_url_download_failed") }
            }
            let rules = try NativeConfigurationStore.parseRoutingRules(text)
            try await store.editRules(id, edit: .save(rules, append: append))
        }
    }
}
