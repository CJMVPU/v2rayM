import Foundation
import V2rayMKit

extension AppModel {
    func startPolling() {
        polling?.cancel()
        polling = Task { [weak self, clock] in
            while !Task.isCancelled {
                do { try await clock.sleep(seconds: 2) } catch { return }
                guard let self else { return }
                await self.pollOnce()
                if !self.ready { return }
            }
        }
    }
    func pollOnce() async {
        let missedWake = sleepDetector.sample()
        if sleepState == .backgroundWake && !lifecycle.displaysAsleep {
            recordSystemWake()
        } else if missedWake && sleepState != .backgroundWake && (proxyRequested || pendingDisconnect) && !shuttingDown {
            recordSystemWake()
        }
        await NativePollingService().poll(PollingAdapter(self))
        guard let runtime = api as? any TransportMaintenance,
              let id = status?.coreSessionID, mayCheckTransport else { return }
        let revision = mutationGeneration, generation = networkRecovery.generation
        let result = await runtime.maintainTransport(session: id, wake: false)
        guard result == .unhealthy, mayCheckTransport, status?.coreSessionID == id,
              connection.isCurrent(revision: revision, recoveryGeneration: generation) else { return }
        beginNetworkRecovery(restart: true)
        healthRestart = (networkRecovery.generation, id)
    }
    private var mayCheckTransport: Bool {
        ready && proxyRequested && !busy && !sleeping && !shuttingDown && !pendingDisconnect &&
        !networkRecovery.active && networkAvailable && !recoveryObservation.updating &&
        recoveryObservation.modeHealthy && observationErrors["runtime"] == nil &&
        observationErrors["operations"] == nil && !Task.isCancelled
    }
    @MainActor private final class PollingAdapter: NativePollingRuntime {
        let owner: AppModel
        init(_ owner: AppModel) { self.owner = owner }
        var canObserve: Bool {
            guard !owner.busy, !owner.shuttingDown else { return false }
            // A pending user stop takes precedence over the background wake gate.
            // NativePollingService returns after cleanup, before any active recovery.
            return !owner.sleeping || (owner.sleepState == .backgroundWake && owner.pendingDisconnect)
        }
        var connection: ConnectionCoordinator { owner.connection }
        var observation: RecoveryObservation { owner.recoveryObservation }
        var now: Date { owner.clock.now() }
        var moduleUpdateActive: Bool { owner.moduleUpdateActive }
        var pendingDisconnect: Bool { owner.pendingDisconnect }
        var disconnectRetryDue: Bool { now >= owner.disconnectRetryAt }
        var operationsObservationValid: Bool { owner.status != nil && owner.observationErrors["operations"] == nil }
        func backendIsRunning() async -> Bool { await owner.backend.isRunning }
        func setBusy(_ busy: Bool) { owner.busy = busy }
        func cancelRecoveryAndObservations() { owner.connection.recovery.cancel(); owner.observations.cancel() }
        func publishBackendExited() {
            owner.ready = false; owner.moduleUpdateActive = false
            owner.error = ClientFailure("backend_exited").localizedDescription
        }
        func restoreSystemProxy() async throws { try await owner.restoreProxy() }
        func retryDisconnect() { owner.setProxyMode(.off) }
        func attemptRecovery() async throws { try await owner.attemptNetworkRecovery() }
        func refresh() async throws { try await owner.refresh(forceMetadata: false) }
        func freshUpdateActivity() async throws -> Bool {
            guard let api = owner.api else { return true }
            let active = try await api.activeOperations()
            return RuntimeUpdateActivity.isActive(active)
        }
        func synchronizeProxyPort() async throws { try await owner.synchronizeProxyPort() }
        func beginRecovery(restart: Bool) { owner.beginNetworkRecovery(restart: restart) }
        func retryRecovery() { owner.connection.recovery.retry(now: now) }
        func reportObservationFailure(_ error: Error) { owner.observationErrors["runtime"] = error.localizedDescription }
        func reportUpdateWaiting() {
            if owner.observationErrors["updates"] != nil {
                owner.moduleUpdateError = "暂时无法读取更新进度，将自动重试"
            }
        }
        func isTransient(_ error: Error) -> Bool { NetworkRecovery.isTransient(error) }
    }
    @discardableResult func refresh(forceMetadata: Bool = true) async throws -> Bool {
        guard let api, !shuttingDown else { return false }
        let revision = mutationGeneration, generation = networkRecovery.generation
        async let statusRead = api.runtimeStatus()
        if moduleUpdateActive {
            await pollModuleProgressOnce()
        }
        let state = try await statusRead
        guard connection.isCurrent(revision: revision, recoveryGeneration: generation) else { return false }
        let now = clock.now()
        status = state; lastStatusRefresh = now; clearObservationError("runtime")
        telemetry.record(state, now: now)
        scheduleObservations(api: api, force: forceMetadata)
        return true
    }
    private func finishModuleObservation() {
        if moduleUpdateActive && NativeModuleUpdateCompletion.finished(starting: updateStarting,
            operations: operations, geoUpdateComplete: moduleProgress?.isComplete == true) {
            moduleUpdateActive = false
        }
    }
    func startModuleProgressPolling() {
        guard moduleUpdateActive, !shuttingDown, api != nil else { stopModuleProgressPolling(); return }
        guard moduleProgressPolling == nil else { return }
        moduleProgressPolling = Task { [weak self, clock] in
            while !Task.isCancelled {
                do { try await clock.sleep(seconds: 0.15) } catch { return }
                guard let self, self.moduleUpdateActive, !self.shuttingDown, self.ready else { return }
                await self.pollModuleProgressOnce()
                if !self.moduleUpdateActive || !self.ready { return }
            }
        }
    }
    func stopModuleProgressPolling() {
        moduleProgressPolling?.cancel()
        moduleProgressPolling = nil
    }
    func pollModuleProgressOnce() async {
        guard moduleUpdateActive, !shuttingDown, let api else { return }
        let revision = mutationGeneration, generation = networkRecovery.generation
        do {
            async let updates = api.geoUpdateProgress()
            async let tasks = api.activeOperations()
            let snapshot = try await (updates, tasks)
            guard connection.isCurrent(revision: revision, recoveryGeneration: generation) else { return }
            moduleProgress = snapshot.0
            if operations != snapshot.1 { operations = snapshot.1 }
            if moduleUpdateError != nil { moduleUpdateError = nil }
            clearObservationError("updates")
            clearObservationError("operations")
            finishModuleObservation()
        } catch {
            guard connection.isCurrent(revision: revision, recoveryGeneration: generation) else { return }
            moduleUpdateError = "暂时无法读取更新进度，将自动重试"
            observationErrors["updates"] = error.localizedDescription
        }
    }
    func clearObservationError(_ topic: String) {
        if observationErrors[topic] != nil { observationErrors[topic] = nil }
    }
    private func scheduleObservations(api: any NativeAPI, force: Bool) {
        let revision = mutationGeneration, generation = networkRecovery.generation
        func schedule(_ topic: String, interval: Double, work: @escaping @MainActor () async throws -> Bool) {
            observations.scheduleCommitted(topic, interval: interval, force: force) { [weak self] in
                do { return try await work() }
                catch {
                    guard let self, !Task.isCancelled,
                          self.connection.isCurrent(revision: revision, recoveryGeneration: generation) else { return false }
                    self.observationErrors[topic] = error.localizedDescription
                    return false
                }
            }
        }
        func current() -> Bool { !Task.isCancelled && connection.isCurrent(revision: revision, recoveryGeneration: generation) }
        schedule("logs", interval: 2) { [self] in
            let tail: LogTail = try await api.logTail(after: logCursor, limit: 10000)
            guard current() else { return false }
            let session = DashboardMonitor.Session(status)
            let entries = session.currentEntries(tail.items)
            let recent = entries.isEmpty ? [] : await connectionParser.recent(entries, since: session.start)
            // A superseded poll must leave its cursor available to the next one.
            guard current(), DashboardMonitor.Session(status) == session else { return false }
            let cleared = logGeneration.map { $0 != tail.generation } ?? false
            if cleared { logBuffer = RollingLogBuffer(); logState.restartHistory() }
            if let host = api as? NativeRuntimeHost {
                if !tail.items.isEmpty || cleared { logState.invalidate(from: host) }
            } else if logBuffer.append(tail.items) || cleared {
                logState.publish(logBuffer)
            }
            logGeneration = tail.generation
            logCursor = tail.latestSequence
            clearObservationError("logs")
            if !recent.isEmpty, let state = status {
                dashboard.update(state: state, recent: recent)
            }
            return true
        }
        schedule("profiles", interval: 30) { [self] in
            let metadata = try await api.profileMetadata()
            guard current() else { return false }
            let value = profileRefresh.reconcile(metadata, selectedID: status?.currentProfileId)
            if profiles != value { profiles = value }; clearObservationError("profiles")
            return true
        }
        schedule("profile-observations", interval: 5) { [self] in
            let values = try await api.profileObservations()
            guard current() else { return false }
            clearObservationError("profile-observations")
            if let updated = profileRefresh.update(values, selectedID: status?.currentProfileId, in: profiles) {
                profiles = updated
            }
            return true
        }
        schedule("routes", interval: 30) { [self] in
            let value = try await api.routingProfiles()
            guard current() else { return false }
            if routes != value { routes = value }; clearObservationError("routes")
            return true
        }
        schedule("tun", interval: 2) { [self] in
            let value = try await api.tunStatus(.normal)
            guard current() else { return false }
            if tun != value { tun = value }; clearObservationError("tun")
            return true
        }
        guard !moduleUpdateActive else { return }
        schedule("operations", interval: 2) { [self] in
            let value = try await api.activeOperations()
            guard current(), !moduleUpdateActive else { return false }
            if operations != value { operations = value }; clearObservationError("operations")
            if value.contains("geo-update") {
                moduleUpdateError = nil
                moduleProgress = nil
                moduleUpdateActive = true
            }
            return true
        }
        schedule("updates", interval: 15) { [self] in
            let value = try await api.geoUpdateProgress()
            guard current(), !moduleUpdateActive else { return false }
            if moduleProgress != value { moduleProgress = value }; clearObservationError("updates")
            return true
        }
    }
}
