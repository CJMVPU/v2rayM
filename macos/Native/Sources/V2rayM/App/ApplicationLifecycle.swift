import Foundation
import V2rayMKit

extension AppModel {
    func connect() async {
        guard !connecting, !ready, !shuttingDown else { return }
        connecting = true; error = nil
        let task = Task { try await NativeStartupService().connect(StartupAdapter(self)) }
        startupOperation = task
        defer { connecting = false; startupOperation = nil }
        do { try await task.value }
        catch { self.error = error.localizedDescription }
    }
    @MainActor private final class StartupAdapter: NativeStartupRuntime {
        let owner: AppModel
        init(_ owner: AppModel) { self.owner = owner }
        func inspectProxyRecovery() async {
            owner.proxyNeedsRecovery = await owner.proxy.needsRecovery
            if owner.proxyNeedsRecovery { owner.message = "检测到上次的代理设置，请点击“恢复系统代理”后继续。" }
        }
        func startBackend() async throws {
            owner.api = try await owner.backend.startClient()
            owner.logCursor = 0
            owner.logGeneration = nil
            owner.logBuffer = RollingLogBuffer()
            owner.logState.restartHistory()
            owner.profileRefresh = ProfileRefresh()
        }
        func readTunState() async throws -> TunModeState {
            guard let api = owner.api else { throw ClientFailure("backend_exited") }
            let state = try await api.tunStatus(.normal); owner.tun = state; return state.domainState
        }
        func disableIdleTunIntent() async throws { try await owner.api?.setTunEnabled(false) }
        func refresh() async throws { try await owner.refresh() }
        var systemProxyEnabled: Bool { owner.systemProxyEnabled }
        func restoreIntent(_ mode: ProxyMode) { owner.connection.restoreIntent(mode) }
        func connected() {
            guard !owner.shuttingDown else { return }
            owner.ready = true; owner.startPolling()
        }
        func stopAfterFailure() async { try? await owner.backend.stop(); owner.api = nil }
    }

    func shutdown() async -> Bool {
        guard !shuttingDown else { return false }
        do {
            guard try await NativeShutdownService().shutdown(ShutdownAdapter(self)) == .stopped else {
                throw ClientFailure("tun_stop_unconfirmed")
            }
            ready = false; api = nil
            connection.request(.off)
            return true
        } catch {
            shuttingDown = false
            self.error = error.localizedDescription
            if ready { startPolling() }
            return false
        }
    }
    @MainActor private final class ShutdownAdapter: NativeShutdownRuntime {
        let owner: AppModel
        var pendingPoll: Task<Void, Never>?
        var pendingModulePoll: Task<Void, Never>?
        init(_ owner: AppModel) { self.owner = owner }
        func quiesce() {
            owner.connection.invalidateObservations()
            owner.shuttingDown = true
            owner.connection.recovery.cancel()
            owner.observations.cancel()
            pendingPoll = owner.polling
            owner.polling?.cancel(); owner.polling = nil
            pendingModulePoll = owner.moduleProgressPolling
            owner.stopModuleProgressPolling()
        }
        func drainPendingWork() async {
            try? await owner.startupOperation?.value
            await pendingPoll?.value
            await pendingModulePoll?.value
            await owner.operation?.value
            try? await owner.settingsOperation?.value
            await owner.observations.waitUntilIdle()
        }
        func restoreSystemProxy() async throws { try await owner.restoreProxy() }
        var requiresTunnelStop: Bool { owner.tun?.enabled == true }
        func stopTunnel() async throws -> TunnelStopEvidence {
            guard let api = owner.api else { throw ClientFailure("backend_exited") }
            try await api.stopCore()
            let stopped = try await api.tunStatus(.fresh)
            return TunnelStopEvidence(ownedProcessIDs: stopped.tunnelProcessIDs, runtimeState: stopped.runtimeState)
        }
        func stopOwnedBackend() async throws { try await owner.backend.stop() }
    }
}
