import SwiftUI
import AppKit
import ServiceManagement
import V2rayMKit

extension AppModel {
    @MainActor final class CommandAdapter: NativeCommandRuntime {
        let owner: AppModel
        init(_ owner: AppModel) { self.owner = owner }
        func observe() async -> Bool { await owner.observeAfterCommand() }
        func synchronizeProxyPort() async throws { try await owner.synchronizeProxyPort() }
        func reconcileFailure(_ error: Error) async {
            if let failure = error as? ProxyModeFailure {
                owner.systemProxyEnabled = failure.systemProxyEnabled
                owner.proxyNeedsRecovery = await owner.proxy.needsRecovery
            }
        }
        func disposition(_ error: Error, finishingDisconnect: Bool) -> CommandFailureDisposition {
            CommandFailurePolicy.resolve(finishingDisconnect: finishingDisconnect, desiredMode: owner.desiredMode,
                transient: NetworkRecovery.isTransient(error), modeSwitchFailure: error is ProxyModeFailure,
                recoveryActive: owner.networkRecovery.active)
        }
        func scheduleRetry(_ disposition: CommandFailureDisposition, error: Error) {
            switch disposition {
            case .retryDisconnect:
                owner.pendingDisconnect = true
                owner.disconnectRetryAt = owner.clock.now().addingTimeInterval(2)
                owner.observationErrors["disconnect"] = error.localizedDescription
            case .retryRecovery: owner.connection.recovery.retry(now: owner.clock.now())
            case .report: break
            }
        }
        var shouldDetachSystemProxy: Bool {
            owner.systemProxyEnabled && owner.status.map(ConnectionCoordinator.shouldDetachSystemProxy) == true
        }
        func restoreSystemProxy() async throws { try await owner.restoreProxy() }
    }
    func observeAfterCommand() async -> Bool {
        do { return try await refresh() }
        catch { lastStatusRefresh = nil; observationErrors["runtime"] = error.localizedDescription; return false }
    }

    func setProxyMode(_ mode: ProxyMode) {
        // An in-flight restart may already have reached the backend. Invalidate
        // its generation now, then stop after it settles so it cannot win later.
        if mode == .off, recoveringInFlight, networkRecovery.active, !shuttingDown {
            connection.request(.off); pendingDisconnect = true
            return
        }
        run({ [self] api in
            if mode != .off && proxyNeedsRecovery { throw ClientFailure("proxy_recovery") }
            let previous = desiredMode
            connection.request(mode)
            if mode == .off { pendingDisconnect = false }
            do {
                systemProxyEnabled = try await ProxyModeSwitch.apply(mode, systemProxyEnabled: systemProxyEnabled,
                    hasSelectedProfile: status?.currentProfileId?.isEmpty == false || !profiles.isEmpty,
                    backend: api, preferences: proxy, checkOtherTunnel: checkTunnel)
            } catch {
                if mode != .off { connection.restoreIntent(previous) }
                throw error
            }
            clearObservationError("disconnect")
            proxyNeedsRecovery = await proxy.needsRecovery
            do { tun = try await api.tunStatus(.normal); clearObservationError("tun") }
            catch { observationErrors["tun"] = error.localizedDescription }
        }, finishingDisconnect: mode == .off)
    }

    func synchronizeProxyPort() async throws {
        guard systemProxyEnabled, let status, status.coreRunning else { return }
        guard let endpoints = status.runningProxyEndpoints ?? status.runningProxyPort.map(ProxyEndpoints.init(loopbackPort:)) else {
            try await restoreProxy()
            throw ClientFailure("proxy_no_usable_listener")
        }
        do { try await proxy.rebind(endpoints: endpoints) }
        catch {
            systemProxyEnabled = await proxy.isEnabled
            proxyNeedsRecovery = await proxy.needsRecovery
            if !systemProxyEnabled && desiredMode == .system {
                connection.request(.off)
                if (error as? ClientFailure)?.code == "proxy_changed", let api {
                    // The system no longer uses this listener. Finish the disconnect
                    // without acquiring ownership of the other application's settings.
                    do { try await api.stopCore() }
                    catch {
                        pendingDisconnect = true
                        disconnectRetryAt = clock.now().addingTimeInterval(2)
                        observationErrors["disconnect"] = error.localizedDescription
                    }
                }
            }
            self.error = error.localizedDescription
            throw error
        }
    }
    func restoreProxy() async throws {
        do {
            let changed = try await proxy.restore()
            systemProxyEnabled = false; proxyNeedsRecovery = false
            if desiredMode == .system { connection.request(.off) }
            if changed { message = ClientFailure("proxy_changed").localizedDescription }
        } catch {
            systemProxyEnabled = await proxy.isEnabled
            proxyNeedsRecovery = await proxy.needsRecovery
            throw error
        }
    }
}
