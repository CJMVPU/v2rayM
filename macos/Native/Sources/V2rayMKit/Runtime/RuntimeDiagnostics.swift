import Foundation
import V2rayMApplication
import V2rayMDomain

extension NativeRuntimeHost {
    private func measureNode(_ node: Profile, action: NativeSpeedAction, settings: SettingsValue,
                             original: SettingsValue, diagnostic: NativeDiagnosticAttempt?) async throws {
        let speedSettings = settings["SpeedTestItem"]
        let download = action == .speedtest || action == .mixedtest
        var speed: Double? = download ? 0 : nil
        var ipInfo: String?
        let delay: Int
        if action == .tcping {
            delay = try await NativeLatencyTest.measure(node)
        } else {
            guard let diagnostic, let config = diagnostic.configuration else { throw ClientFailure("speedtest_invalid_profile") }
            let udp = action == .udptest
            let showIP = !udp && !settings["UiItem"]["HideColumnIpInfo"].flag
            let request: SettingsValue = .object([
                "action": .string(udp ? "udp" : "realping"),
                "url": speedSettings[udp ? "UdpTestTarget" : "SpeedPingTestUrl"], "timeout": speedSettings["SpeedTestTimeout"],
                "downloadURL": download ? speedSettings["SpeedTestUrl"] : .null, "ipURL": showIP ? speedSettings["IPAPIUrl"] : .null
            ])
            let result = try await loadEmbedded().measure(id: diagnostic.id, configuration: config, assets: geoAssets.active(), request: request)
            if result["interrupted"].flag { return }
            delay = Int(result["delay"].text) ?? -1
            if download, let rate = Double(result["speed"].text), rate > 0 { speed = (rate * 10).rounded() / 10 }
            if showIP && delay > 0 { ipInfo = NativeLatencyTest.ipDescription(result["ipInfo"]) }
        }
        try Task.checkCancellation()
        guard try await store.recordLatency(delay, for: node, speed: speed, ipInfo: ipInfo, original: original, attempt: diagnostic) else { return }
        history.append(source: "speedtest", lines: ["\(node.remarks) · \(delay) ms" + (speed.map { String(format: " · %.1f MB/s", $0) } ?? "")])
    }

    private func startLatencyTests(ids: [String], action: NativeSpeedAction = .tcping, single: Bool = false) async throws {
        guard tasks.speedTest == nil else { throw ClientFailure("speedtest_busy") }
        let wanted = Set(ids)
        let selected = try await store.profileCatalog(group: wanted.isEmpty ? nil : "").filter { wanted.isEmpty || wanted.contains($0.id) }
        if single && selected.first?.canTest != true { throw ClientFailure("speedtest_invalid_profile") }
        let supported = ["vMess", "vless", "trojan", "shadowsocks", "hysteria2", "wireGuard", "masque", "socks", "http", "custom", "outbound", "proxyChain", "policyGroup"]
        if action != .tcping && selected.contains(where: { $0.coreType != "xray" || !supported.contains($0.protocol) }) {
            throw ClientFailure("speedtest_core_unsupported")
        }
        let nodes = selected.filter { $0.canTest || (action != .tcping && ["proxyChain", "policyGroup", "outbound"].contains($0.protocol)) }
        guard !nodes.isEmpty else { throw ClientFailure("speedtest_profile_selection_required") }
        let snapshot = action == .tcping ? nil : try await store.configurationSnapshot()
        let settings: SettingsValue
        if let snapshot { settings = snapshot.configuration.settings } else { settings = try await store.readSettings() }
        let concurrency = action == .speedtest ? 1 : action == .mixedtest ? max(1, Int(settings["SpeedTestItem"]["MixedConcurrencyCount"].text) ?? 10) : 10
        guard initialized, !closing, operation == nil, tasks.speedTest == nil else { throw ClientFailure("speedtest_busy") }
        tasks.speedTest = Task {
            defer { tasks.speedTest = nil }
            do {
                try await withThrowingTaskGroup(of: Void.self) { group in
                    var pending = nodes.makeIterator()
                    func enqueue(_ node: Profile) {
                        group.addTask {
                            let original: SettingsValue?
                            if let snapshot { original = snapshot.original(node.id) }
                            else { original = try? await self.store.profileDocument(id: node.id) }
                            guard let original else { return }
                            try Task.checkCancellation()
                            let diagnostic = snapshot.map { NativeDiagnosticAttempt(node: node, snapshot: $0) }
                            do {
                                try await self.measureNode(node, action: action, settings: settings, original: original, diagnostic: diagnostic)
                            } catch {
                                try Task.checkCancellation()
                                try await self.store.recordLatency(-1, for: node, speed: action == .speedtest || action == .mixedtest ? 0 : nil, original: original, attempt: diagnostic)
                            }
                        }
                    }
                    for _ in 0..<min(concurrency, nodes.count) { if let next = pending.next() { enqueue(next) } }
                    while try await group.next() != nil {
                        try Task.checkCancellation()
                        if let next = pending.next() { enqueue(next) }
                    }
                }
            } catch {
                if !Task.isCancelled { history.append(source: "speedtest", lines: ["测速失败"]) }
            }
        }
    }

    public func testLatency(_ id: String) async throws {
        try requireActive()
        try await startLatencyTests(ids: [id], single: true)
    }

    public func testProfiles(_ ids: [String], action: NativeSpeedAction) async throws {
        try requireActive()
        try await startLatencyTests(ids: ids, action: action)
    }

    public func cancelSpeedTests() async throws {
        try requireActive()
        tasks.speedTest?.cancel()
        await tasks.speedTest?.value
    }

    public func clearStatistics() async throws {
        try await mutate("clearStatistics") {
            if let sampler = trafficSampler { await sampler.setStatistics(false) }
            do { try await store.clearStatistics() }
            catch {
                if let sampler = trafficSampler { await sampler.setStatistics(try await store.readSettings()["GuiItem"]["EnableStatistics"].flag) }
                throw error
            }
            if let sampler = trafficSampler { await sampler.setStatistics(try await store.readSettings()["GuiItem"]["EnableStatistics"].flag) }
        }
    }
}
