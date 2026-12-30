import Foundation
import V2rayMApplication
import V2rayMDomain

extension NativeRuntimeHost {
    // Resolve once for the entire operation, including regional templates.
    // In TUN mode Xray routes this process ("self/") directly to avoid loops,
    // so unless the caller explicitly forces direct mode, route through the
    // local mixed listener so active TUN routing rules apply normally.
    static func resolveRuleEndpoints(required: Bool, allowTunnelRouting: Bool, serving: RuntimeSession?) throws -> ProxyEndpoints? {
        let route: DownloadRoute = required ? .proxyRequired : .direct
        do {
            if let endpoint = try route.endpoint(serving?.endpoints) { return endpoint }
            if allowTunnelRouting, serving?.tun == true,
               let endpoint = serving?.endpoints, endpoint.preferredPort != nil {
                return endpoint
            }
            return nil
        }
        catch { throw ClientFailure("geo_proxy_unavailable", "请先连接代理，或右键点击「更新数据」选择本次直连。") }
    }

    func ruleEndpoints(_ required: Bool, allowTunnelRouting: Bool = true) throws -> ProxyEndpoints? {
        try Self.resolveRuleEndpoints(required: required, allowTunnelRouting: allowTunnelRouting, serving: serving)
    }

    public func applyRegion(_ name: String) async throws {
        try requireActive()
        let region = ["0":"default","1":"russia","2":"iran"][name] ?? name.lowercased()
        let standard = try RegionalSources.standard(region)
        guard tasks.regionTask == nil, tasks.updateTask == nil, operation == nil, !closing else { throw ClientFailure("operation_in_progress") }
        let sources = presetSources[region] ?? standard
        let task = Task {
            let base = try await store.regionSnapshot()
            let useProxy = try await store.readSettings()["CheckUpdateItem"]["UpdateViaProxy"].flag
            let endpoints = try ruleEndpoints(useProxy)
            let stager = try await store.presetStager(proxyEndpoints: endpoints)
            async let dns = stager.dns(region: region, sources: sources, existing: base.dns)
            async let routes = stager.routes(source: region == "default" ? "" : sources.routingTemplate, base: base, explicitImport: false)
            let candidate = try geoAssets.newGeneration()
            var ownsCandidate = true
            defer { if ownsCandidate { try? FileManager.default.removeItem(at: candidate) } }
            try await NativeGeoAssets.download(to: candidate, source: sources.geoPattern, proxyEndpoints: endpoints) { _, _, _ in }
            try await loadEmbedded().validateGeoDirectory(candidate)
            let staged = try await (dns, routes)
            try Task.checkCancellation()
            return try await mutate("regionalPreset") {
                let old = serving
                guard try await store.regionSnapshot() == base else { throw ClientFailure("regional_preset_conflict") }
                let previous = try RegionalRecovery(generation: geoAssets.currentGeneration(), runningNode: old?.id)
                try await store.beginEdit(table: .routes, regional: previous)
                var reconnect = false
                do {
                    try await store.applyRegion(sources: sources, dns: staged.0, routes: staged.1)
                    try Task.checkCancellation()
                    if let old {
                        reconnect = true
                        try await disconnect()
                        try await launchSelected(id: old.id, geoDirectory: candidate)
                    }
                    try Task.checkCancellation()
                    try geoAssets.commit(candidate)
                    ownsCandidate = false
                    try await store.finishEdit()
                    try? geoAssets.cleanUnused()
                } catch {
                    let cause = error
                    do {
                        try await Task {
                            if reconnect { try await self.disconnect() }
                            try await self.store.recoverEdit(keepJournal: true)
                            if reconnect, let old { try await self.launchSelected(id: old.id) }
                            try await self.store.finishEdit()
                        }.value
                    } catch let rollback {
                        throw ClientFailure((cause as? ClientFailure)?.code ?? (rollback as? ClientFailure)?.code ?? "runtime_cleanup_failed",
                                            cause.localizedDescription + " · " + rollback.localizedDescription)
                    }
                    throw cause
                }
            }
        }
        tasks.regionTask = task
        defer { tasks.regionTask = nil }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    private func geoDownloadProgress(transfer: UUID, files: Int, bytes: Int64, total: Int64?) {
        guard geoTransferID == transfer, let previous = latestGeoProgress, previous.phase == "downloading" else { return }
        guard files >= (previous.completedFiles ?? 0) else { return }
        if files == previous.completedFiles && bytes < (previous.downloadedBytes ?? 0) { return }
        latestGeoProgress = ModuleUpdateProgress(phase: "downloading", isComplete: false,
            success: false, downloadedBytes: bytes, totalBytes: total, completedFiles: files, totalFiles: 2)
    }

    private func runGeoUpdate(proxyOverride: Bool?) async throws {
        let settings = try await store.readSettings()
        let source = settings["ConstItem"]["GeoSourceUrl"].text
        let useProxy = proxyOverride ?? settings["CheckUpdateItem"]["UpdateViaProxy"].flag
        let endpoints = try ruleEndpoints(useProxy, allowTunnelRouting: proxyOverride != false)
        let candidate = try geoAssets.newGeneration()
        var committed = false
        defer { if !committed { try? FileManager.default.removeItem(at: candidate) } }
        func publish(_ phase: String, done: Bool = false) {
            latestGeoProgress = ModuleUpdateProgress(phase: phase, isComplete: done, success: done)
        }
        let transfer = UUID()
        geoTransferID = transfer
        defer { geoTransferID = nil }
        publish("downloading")
        try await NativeGeoAssets.download(to: candidate, source: source,
                                           proxyEndpoints: endpoints) { [weak self] count, bytes, total in
            await self?.geoDownloadProgress(transfer: transfer, files: count, bytes: bytes, total: total)
        }
        publish("verifying")
        try await loadEmbedded().validateGeoDirectory(candidate)
        try await mutate("applyGeoFiles", waitingForGeoActivation: { publish("waiting-to-apply") }) {
            try Task.checkCancellation()
            guard try await store.readSettings()["ConstItem"]["GeoSourceUrl"].text == source else {
                throw ClientFailure("geo_update_source_changed")
            }
            if try geoAssets.matchesActive(candidate) { return }
            let old = serving
            if old != nil { publish("stopping-core"); try await disconnect() }
            do {
                if let old {
                    publish("restarting-core")
                    try await launchSelected(id: old.id, geoDirectory: candidate)
                }
                try Task.checkCancellation()
                try geoAssets.commit(candidate)
                committed = true
            } catch {
                let cause = error
                if let old {
                    publish("rolling-back")
                    do {
                        try await Task {
                            try await self.disconnect()
                            try await self.launchSelected(id: old.id)
                        }.value
                    } catch let rollback {
                        throw ClientFailure((cause as? ClientFailure)?.code ?? (rollback as? ClientFailure)?.code ?? "runtime_cleanup_failed",
                                            cause.localizedDescription + " · " + rollback.localizedDescription)
                    }
                }
                throw cause
            }
        }
        do { try geoAssets.cleanUnused() } catch { history.append(source: "update", lines: ["旧 Geo 文件将在启动时清理"]) }
        publish("completed", done: true)
    }

    public func geoUpdateProgress() throws -> ModuleUpdateProgress? {
        try requireActive()
        return latestGeoProgress
    }

    public func submitGeoUpdate(useProxy: Bool?) throws {
        try requireActive()
        guard tasks.updateTask == nil, tasks.regionTask == nil, operation == nil else { throw ClientFailure("core_update_busy") }
        latestGeoProgress = ModuleUpdateProgress(phase: "queued", isComplete: false, success: false)
        tasks.updateTask = Task {
            defer { tasks.updateTask = nil }
            do {
                try Task.checkCancellation()
                try await runGeoUpdate(proxyOverride: useProxy)
            } catch {
                let failure = error as? ClientFailure
                let safeDetail = ["geo_download_failed", "geo_activation_timeout", "geo_proxy_unavailable"].contains(failure?.code ?? "") ? failure?.detail : nil
                let detail = Task.isCancelled ? "已取消" : safeDetail ?? failure?.code ?? "module_update_failed"
                latestGeoProgress = ModuleUpdateProgress(phase: "failed", isComplete: true, success: false,
                                                                  detail: detail)
                history.append(source: "update", lines: ["GeoFiles " + detail])
            }
        }
    }

    public func saveGeoPreferences(_ input: SettingsValue) async throws {
        try await mutate("updatePreferences") {
            let prefs = try NativeGeoUpdatePreferences.applying(input, to: await store.readSettings())
            try await store.writeSettings(prefs)
        }
    }
}
