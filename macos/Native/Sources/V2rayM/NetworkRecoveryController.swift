import SwiftUI
import AppKit
import ServiceManagement
import V2rayMKit

extension AppModel {
    // Only defer active recovery following system sleep. Turning off the
    // display alone must not suspend normal background proxy maintenance.
    func recordSystemWake() {
        sleepState = lifecycle.displaysAsleep ? .backgroundWake : .awake
        lastWakeAt = clock.now()
        beginWakeRecovery()
    }

    func beginWakeRecovery() {
        _ = sleepDetector.sample()
        // A physical path change must still rebind the outbound interface and routes.
        let requiresRebind = networkRecovery.needsRestart && wakeGeneration != networkRecovery.generation
        beginNetworkRecovery(restart: true)
        if !requiresRebind { wakeGeneration = networkRecovery.generation }
    }
    func beginNetworkRecovery(restart: Bool) {
        guard !shuttingDown, proxyRequested else { return }
        let generation = connection.recovery.generation
        connection.recovery.begin(restart: restart, now: clock.now())
        if generation != connection.recovery.generation { lastStatusRefresh = nil }
    }
    func attemptNetworkRecovery() async throws {
        guard let api, networkRecovery.canAttempt(awake: !sleeping, networkAvailable: networkAvailable, now: clock.now()) else { return }
        // Serialize recovery with user mutations and module updates.
        busy = true; recoveringInFlight = true
        defer {
            busy = false; recoveringInFlight = false
            if pendingDisconnect {
                pendingDisconnect = false
                setProxyMode(.off)
            }
        }
        switch try await NetworkRecoveryService().attempt(RecoveryAdapter(self, api: api), now: clock.now()) {
        case .waiting, .completed: break
        case .proxyRecoveryRequired: throw ClientFailure("proxy_recovery")
        case .coreStartFailed: throw ClientFailure("core_start_failed")
        }
    }
    var recoveryObservation: RecoveryObservation {
        RecoveryObservation(awake: !sleeping, networkAvailable: networkAvailable,
            desiredMode: desiredMode, systemProxyEnabled: systemProxyEnabled,
            tunEnabled: tun?.enabled == true, tunRunning: tun?.isRunning == true,
            coreRunning: status?.coreRunning == true, runtimeState: status?.runtimeState ?? "",
            coreStartedAt: status?.coreStartedAt,
            updating: moduleUpdateActive || RuntimeUpdateActivity.isActive(operations),
            proxyNeedsRecovery: proxyNeedsRecovery,
            coreSessionID: status?.coreSessionID, inactiveTunSessionID: tun?.confirmedInactiveSessionID)
    }
    @MainActor private final class RecoveryAdapter: NativeRecoveryRuntime {
        let owner: AppModel
        let api: any NativeAPI
        init(_ owner: AppModel, api: any NativeAPI) { self.owner = owner; self.api = api }
        var recovery: NetworkRecovery {
            get { owner.connection.recovery }
            set { owner.connection.recovery = newValue }
        }
        var observation: RecoveryObservation { owner.recoveryObservation }
        func refresh(generation: Int, includeOperations: Bool) async throws {
            try await owner.refresh()
            let operations: [String]? = includeOperations ? try await api.activeOperations() : nil
            let tun = try await api.tunStatus(.fresh)
            try Task.checkCancellation()
            guard generation == recovery.generation else { return }
            if let operations { owner.operations = operations }
            owner.tun = tun
        }
        func reconcileMode() async throws {
            do {
                owner.systemProxyEnabled = try await ProxyModeSwitch.apply(owner.desiredMode, systemProxyEnabled: owner.systemProxyEnabled,
                    hasSelectedProfile: owner.status?.currentProfileId?.isEmpty == false || !owner.profiles.isEmpty,
                    backend: api, preferences: owner.proxy, checkOtherTunnel: owner.checkTunnel)
            } catch {
                if let failure = error as? ProxyModeFailure {
                    owner.systemProxyEnabled = failure.systemProxyEnabled
                    owner.proxyNeedsRecovery = await owner.proxy.needsRecovery
                }
                throw error
            }
        }
        func checkBeforeConnecting() async throws {
            try await TunModeChange.checkBeforeConnecting(backend: api, checkOtherTunnel: owner.checkTunnel)
        }
        func startOrRestartCore(restart: Bool) async throws {
            let generation = recovery.generation
            if restart, owner.wakeGeneration == generation, observation.modeHealthy,
               observation.runtimeState == "running", !observation.lostTun,
               let id = observation.coreSessionID, let runtime = api as? any TransportMaintenance {
                let result = await runtime.maintainTransport(session: id, wake: true)
                try Task.checkCancellation()
                guard generation == recovery.generation, !owner.pendingDisconnect, !owner.shuttingDown,
                      observation.coreSessionID == id else { throw CancellationError() }
                switch result {
                case .healthy, .renewed: return
                case .busy: throw RecoveryDeferral.busy
                case .staleSession: throw RecoveryDeferral.superseded
                case .cancelled: throw RecoveryDeferral.cancelled
                case .unsupported, .unhealthy: break
                }
            }
            if restart, let pending = owner.healthRestart, pending.generation == generation {
                if pending.session != observation.coreSessionID && observation.modeHealthy { return }
                if pending.session == observation.coreSessionID, observation.modeHealthy,
                   let runtime = api as? any TransportMaintenance {
                    do { try await runtime.restartForHealth(session: pending.session) }
                    catch let failure as ClientFailure where failure.code == "operation_in_progress" { throw RecoveryDeferral.busy }
                    return
                }
            }
            if restart { try await api.restartCore() }
            else { try await api.startCore() }
        }
        func synchronizeProxyPort() async throws { try await owner.synchronizeProxyPort() }
    }
}
