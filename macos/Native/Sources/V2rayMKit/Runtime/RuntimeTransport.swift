import Foundation
import V2rayMApplication
import V2rayMDomain

extension NativeRuntimeHost {
    public func restartForHealth(session: UUID) async throws {
        try await mutate("recoverTransport") {
            try Task.checkCancellation()
            guard let active = serving, active.sessionID == session else { return }
            guard tasks.updateTask == nil, tasks.regionTask == nil, tasks.speedTest == nil else {
                throw ClientFailure("operation_in_progress")
            }
            guard healthRestarts.accept(active.id) else { return }
            history.append(source: "runtime", lines: ["[Warning] 已受理连接健康恢复，重启当前节点"])
            try await disconnect()
            try await launchSelected(id: active.id)
        }
    }

    func refreshHealthEndpoint(_ settings: SettingsValue) async {
        guard let session = serving, session.supportsRenewal else { return }
        let endpoint = HealthEndpoint.validated(settings["SpeedTestItem"]["SpeedPingTestUrl"].text)
        guard endpoint != session.healthEndpoint else { return }
        serving?.healthEndpoint = endpoint
        // The edit is already committed. Finish cancelling even if the editor disappears.
        let core = embedded
        let baseline = await Task { await core?.transportSample(for: session.sessionID, flags: 4) }.value
        guard serving?.sessionID == session.sessionID else { return }
        transportHealth.reset(to: baseline)
        if endpoint == nil { history.append(source: "runtime", lines: ["自动健康检查暂停，延迟测试地址需使用 HTTPS"]) }
    }

    public func maintainTransport(session: UUID, wake: Bool) async -> TransportMaintenanceResult {
        let endpoint = healthEndpoint
        func blocked() -> TransportMaintenanceResult? {
            if Task.isCancelled || closing { return .cancelled }
            guard initialized, serving?.sessionID == session else { return .staleSession }
            if operation != nil || tasks.updateTask != nil || tasks.regionTask != nil || tasks.speedTest != nil || endpoint != healthEndpoint { return .busy }
            guard runtimeFailure == nil else { return .unhealthy }
            if wake && serving?.supportsRenewal != true { return .unsupported }
            return nil
        }
        if let reason = blocked() { return reason }
        guard maintaining == nil else { return .busy }
        guard let embedded else { return .unhealthy }
        maintaining = session
        defer { maintaining = nil }
        let totals = await embedded.transportSample(for: session, flags: wake ? 7 : 0, endpoint: wake ? endpoint : nil)
        if let reason = blocked() { return reason }
        guard let totals else { return .unhealthy }
        if wake {
            transportHealth.reset(to: totals)
            history.append(source: "runtime", lines: ["网络唤醒，已更新 XHTTP 和 DoH 连接池，保留当前代理会话"])
            return .renewed
        }
        let now = Date()
        // A blocked restart must not also suppress the next permitted probe.
        let restartAllowed = serving.map { $0.supportsRenewal && healthRestarts.permits($0.id) } ?? false
        let (sample, action) = transportHealth.consume(totals, now: now, restartAllowed: restartAllowed)
        if let line = transportHealth.takeDNSReport(now: now) {
            history.append(source: "runtime", lines: [line])
        }
        if sample.ProbeMS != 0 {
            let result = sample.ProbeMS > 0 ? "响应耗时 " + String(sample.ProbeMS) + "ms" : "未收到响应"
            history.append(source: "runtime", lines: ["代理 HTTPS 检查 " + result])
        }
        if action.restart {
            history.append(source: "runtime", lines: ["[Warning] 连接池更新后代理仍连续失败，申请恢复会话。" + sample.summary])
            return .unhealthy
        }
        let probeEndpoint = action.probe ? endpoint : nil
        if action.flags != 0 || probeEndpoint != nil {
            let updated = await embedded.transportSample(for: session, flags: action.flags, endpoint: probeEndpoint)
            if let blocked = blocked() { return blocked }
            guard updated != nil else { return .unhealthy }
            let renewal = switch (action.xhttp, action.dns) {
            case (true, true): "代理和解析同时异常，已更新 XHTTP 和 DoH 连接池。"
            case (true, false): "XHTTP 连续失败，已更新 XHTTP 连接池。"
            case (false, true): "DoH 连续失败，已更新 DoH 连接池。"
            case (false, false): ""
            }
            let detail = renewal + (probeEndpoint == nil ? "" : "发起代理 HTTPS 检查。")
            history.append(source: "runtime", lines: ["[Warning] " + detail + sample.summary])
        } else if transportHealth.reportStall(sample) {
            history.append(source: "runtime", lines: ["[Warning] XHTTP 等待响应头缓慢或超时。" + sample.summary])
        }
        return action.flags != 0 ? .renewed : .healthy
    }
}
