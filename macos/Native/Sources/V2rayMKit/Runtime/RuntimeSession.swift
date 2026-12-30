import Foundation
import Darwin
import TunShared
import V2rayMApplication
import V2rayMDomain

struct RuntimeSession: Sendable {
    let id: String
    var name: String
    let endpoints: ProxyEndpoints?
    let pid: Int32
    let tun: Bool
    let started: String
    let sessionID: UUID
    let logStartCursor: Int64
    let supportsRenewal: Bool
    var healthEndpoint: String?
}

extension NativeRuntimeHost {
    public func proxyConnection() async throws -> ProxyConnection {
        try requireActive()
        let current = try await state()
        return ProxyConnection(running: current.coreRunning, endpoints: current.runningProxyEndpoints)
    }
    public func startCore() async throws {
        try await mutate("start") { try await launchSelected() }
    }

    public func stopCore() async throws {
        try await mutate("stop") { try await disconnect() }
    }

    public func restartCore() async throws {
        try await mutate("restart") {
            try await disconnect()
            try await launchSelected()
        }
    }

    public func setTunEnabled(_ enabled: Bool) async throws {
        try await mutate("mode") {
            let original = try await store.readSettings()
            guard original["TunModeItem"]["EnableTun"].flag != enabled else { return }
            if enabled {
                guard mayContactHelper else { throw ClientFailure("mac_tun_helper_unavailable") }
                let status = await helper.status(fresh: true, requiresIPv6: original["TunModeItem"]["EnableIPv6Address"].flag)
                guard status.success else { throw ClientFailure(status.code == "helper_protocol_mismatch" ? status.code : "mac_tun_helper_unavailable") }
            }
            var changed = original
            changed["TunModeItem"]["EnableTun"] = .bool(enabled)
            try await changeSettings(from: original, to: changed, connect: serving != nil)
        }
    }

    func changeSettings(from original: SettingsValue, to updated: SettingsValue, connect: Bool) async throws {
        let previous = serving
        if original == updated {
            if !connect { return }
            if let previous, previous.id == updated["IndexId"].text,
               previous.tun == updated["TunModeItem"]["EnableTun"].flag,
               !cleanupPending, runtimeFailure == nil, await embedded?.running == true { return }
        }
        if connect && previous != nil { try await disconnect() }
        do {
            try await store.writeSettings(updated)
            if connect { try await launchSelected() }
        } catch {
            let first = error
            do {
                try await Task {
                    try await store.writeSettings(original)
                    if connect, let previous {
                        try await disconnect()
                        try await launchSelected(id: previous.id)
                    }
                }.value
            } catch let rollback {
                throw ClientFailure((first as? ClientFailure)?.code ?? (rollback as? ClientFailure)?.code ?? "runtime_cleanup_failed",
                                    first.localizedDescription + " · " + rollback.localizedDescription)
            }
            throw first
        }
    }

    func disconnect() async throws {
        await trafficSampler?.stop(flush: true)
        trafficSampler = nil
        try await cleanSession(ownedBy: nil)
        await collectCoreLogs()
        if serving != nil {
            if let line = transportHealth.finishDNSReport(now: Date()) {
                history.append(source: "runtime", lines: [line])
            }
            history.append(source: "runtime", lines: ["Xray 已停止"])
        }
        serving = nil
        failure = nil
    }

    private func cleanSession(ownedBy id: UUID?) async throws {
        // A cancelled startup still owns the rollback. The helper keeps its receipt
        // token and the library keeps its owner until their respective stops succeed.
        let library = embedded, helper = helper
        do {
            try await Task {
                try await RuntimeSessionCleanup.run(stopCore: {
                    if let id { try await library?.stop(ifOwnedBy: id) }
                    else { try await library?.stop() }
                }, restoreNetwork: { try await helper.stop() })
            }.value
            cleanupPending = false
        } catch {
            cleanupPending = true
            failure = (error as? ClientFailure)?.code ?? "runtime_cleanup_failed"
            throw error
        }
    }

    static func prePort(for node: SettingsValue) -> Int? {
        guard node["configType"].text == "custom", let port = Int(node["preSocksPort"].text), (1...65535).contains(port) else { return nil }
        return port
    }

    func launchSelected(id: String? = nil, geoDirectory: URL? = nil, snapshot: XrayConfigurationSnapshot? = nil) async throws {
        do {
            try await startSelected(id: id, geoDirectory: geoDirectory, snapshot: snapshot)
        } catch {
            await collectCoreLogs()
            let reason = (error as? ClientFailure)?.detail ?? error.localizedDescription
            history.append(source: "runtime", lines: ["[Error] Xray 启动失败 · " + reason])
            throw error
        }
    }

    private func startSelected(id: String?, geoDirectory: URL?, snapshot: XrayConfigurationSnapshot?) async throws {
        if cleanupPending { try await disconnect() }
        let inputs: XrayConfigurationSnapshot
        if let snapshot { inputs = snapshot } else { inputs = try await store.configurationSnapshot() }
        let settings = inputs.configuration.settings
        let id = id ?? settings["IndexId"].text
        guard !id.isEmpty else { throw ClientFailure("profile_not_selected") }
        let tun = settings["TunModeItem"]["EnableTun"].flag
        if let previous = serving {
            let alive = await embedded?.running == true && runtimeFailure == nil
            if previous.id == id && previous.tun == tun && alive { return }
            if !alive {
                try await disconnect()
            }
        }
        guard serving == nil else { throw ClientFailure("operation_in_progress") }
        guard let node = inputs.nodesByID[id] else { throw ClientFailure("profile_not_found") }
        if tun {
            guard mayContactHelper else { throw ClientFailure("mac_tun_helper_unavailable") }
            try await checkTunnelConflict()
        }
        let device = tun ? "utun" + String((0..<1024).first { if_nametoindex("utun" + String($0)) == 0 } ?? 1024) : nil
        var generated = try inputs.generate(nodeID: id, metricsPort: nil, tunnelInterface: device,
                                                                  hasGlobalIPv6: tun && Self.hasGlobalIPv6())
        let custom = node["configType"].text == "custom"
        let prePort = Self.prePort(for: node)
        let frontend: SettingsValue
        if let prePort {
            frontend = try inputs.generate(nodeID: id, metricsPort: nil, preSocksPort: prePort)
        } else { frontend = generated }
        let endpoints = XrayInbound.proxyEndpoints(frontend["inbounds"].items)
        do {
            let source = try geoDirectory ?? geoAssets.active()
            let pid: Int32
            let sessionID = UUID()
            let logStartCursor = history.cursor
            let library = try loadEmbedded()
            let logs = dataDirectory.appendingPathComponent("guiLogs")
            if !custom && settings["CoreBasicItem"]["LogEnabled"].flag || frontend["log"]["access"].text.hasPrefix(logs.path + "/") {
                try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try await library.maintainLogDirectory(logs)
            }
            if tun {
                do {
                    let (name, handle) = try await helper.prepare(config: generated, token: sessionID) {
                        Task { try? await library.stop(ifOwnedBy: sessionID) }
                    }
                    defer { try? handle.close() }
                    var inbounds = generated["inbounds"].items
                    if let index = inbounds.firstIndex(where: { $0["protocol"].text == "tun" }) {
                        inbounds[index]["settings"]["name"] = .string(name)
                    }
                    generated["inbounds"] = .array(inbounds)
                    try await library.start(config: generated, assets: source, tunnel: handle, sessionID: sessionID)
                    try await helper.activate(token: sessionID)
                    try Task.checkCancellation()
                    pid = getpid()
                } catch {
                    let cause = error
                    do { try await cleanSession(ownedBy: sessionID) }
                    catch {
                        throw ClientFailure((error as? ClientFailure)?.code ?? "runtime_cleanup_failed",
                                            cause.localizedDescription + " · " + error.localizedDescription)
                    }
                    throw cause
                }
            } else {
                let displayLogs = !custom || node["displayLog"] == .null || node["displayLog"].flag
                try await library.start(config: frontend, assets: source, sessionID: sessionID,
                                               custom: prePort == nil ? nil : generated, displayLogs: displayLogs)
                pid = getpid()
            }
            transportHealth = TransportHealth()
            let supportsRenewal = !custom && node["network"].text == "xhttp"
            serving = RuntimeSession(id: id, name: node["remarks"].text, endpoints: endpoints, pid: pid,
                tun: tun, started: DashboardStatus.timestamp(Date()), sessionID: sessionID,
                logStartCursor: logStartCursor,
                supportsRenewal: supportsRenewal, healthEndpoint: supportsRenewal ? HealthEndpoint.validated(settings["SpeedTestItem"]["SpeedPingTestUrl"].text) : nil)
            let gui = settings["GuiItem"]
            if frontend["stats"] != .null && (gui["DisplayRealTimeSpeed"].flag || gui["EnableStatistics"].flag) {
                let sampler = NativeTrafficSampler(store: store, nodeID: id, statistics: gui["EnableStatistics"].flag,
                    onFailure: { [history] in history.append(source: "runtime", lines: ["[Warning] 流量采样或入库未完成，将重试保存"]) }) {
                    await library.trafficKiB(for: sessionID)
                }
                trafficSampler = sampler
                await sampler.start()
            }
            failure = nil
            history.append(source: "runtime", lines: ["Xray 已启动"])
        } catch {
            failure = (error as? ClientFailure)?.code ?? "core_start_failed"
            throw error
        }
    }

    static func hasGlobalIPv6() -> Bool {
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0 else { return false }
        defer { freeifaddrs(interfaces) }
        let requiredFlags = UInt32(IFF_UP | IFF_RUNNING)
        var cursor = interfaces
        while let entry = cursor?.pointee {
            cursor = entry.ifa_next
            guard let address = entry.ifa_addr, address.pointee.sa_family == AF_INET6,
                  (entry.ifa_flags & requiredFlags) == requiredFlags else { continue }
            if let rawName = entry.ifa_name {
                let name = String(cString: rawName)
                if name.hasPrefix("utun") || name.hasPrefix("awdl") || name.hasPrefix("llw") || name.hasPrefix("lo") {
                    continue
                }
            }
            let inet = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
            if withUnsafeBytes(of: inet, { ($0.first ?? 0) & 0xe0 == 0x20 }) { return true }
        }
        return false
    }
    static func freeLoopbackPort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ClientFailure("invalid_port") }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0 }
        }
        guard ok else { throw ClientFailure("invalid_port") }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
