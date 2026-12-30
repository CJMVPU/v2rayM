import Foundation
import Darwin
import os
import OSLog
import TunShared
import TunNetworkControl

final class SessionEndpoint: NSObject, TunHelperProtocol, @unchecked Sendable {
    private static let logger = Logger(subsystem: HelperIdentity.service, category: "session")
    let queue = DispatchQueue(label: "v2rayM.tun.session")
    let cancellation = HelperCancellation()
    let recovery: SessionRecoveryStore
    let limiter: SlotLimiter
    private let owner: uid_t
    private let slot = UUID()
    private let ownsLease = OSAllocatedUnfairLock(initialState: false)
    private var sessionToken: UUID?
    private var lease: NetworkLease?
    var hasActiveLease: Bool { ownsLease.withLock { $0 } }

    init(limiter: SlotLimiter, recovery: SessionRecoveryStore, owner: uid_t) {
        self.owner = owner
        self.limiter = limiter
        self.recovery = recovery
    }

    func openTunnel(_ parameters: Data, withReply reply: @escaping @Sendable (Data, FileHandle?) -> Void) {
        queue.async {
            var accepted = false
            do {
                guard !self.cancellation.isCancelled, self.sessionToken == nil, parameters.count <= 1024 * 1024 else {
                    throw HelperFailure("tunnel_request_invalid")
                }
                let plan = try JSONDecoder().decode(TunnelNetworkPlan.self, from: parameters)
                let configuration = try plan.interfaceConfiguration()
                guard self.limiter.acquire(self.slot) else { throw HelperFailure("tunnel_busy") }
                let tokenText = plan.token.uuidString
                var receiptReserved = false
                let lease: NetworkLease
                do {
                    guard try self.recovery.begin(tokenText, owner: self.owner) else {
                        throw HelperFailure("session_token_invalid")
                    }
                    receiptReserved = true
                    lease = try NetworkLease(plan, configuration: configuration)
                } catch {
                    if receiptReserved { self.recovery.abortPending(tokenText, owner: self.owner) }
                    self.limiter.release(self.slot)
                    throw error
                }
                accepted = true
                self.sessionToken = plan.token
                self.lease = lease
                self.ownsLease.withLock { $0 = true }
                var response = HelperResponse(state: "prepared")
                response.leaseAccepted = true
                response.tunnelInterface = lease.name
                reply(try JSONEncoder().encode(response), lease.handle)
            } catch {
                let code = (error as? HelperFailure)?.description ?? "tunnel_prepare_failed"
                Self.logger.error("openTunnel failed: \(code, privacy: .public)")
                var failure = HelperResponse(success: false, code: code, state: "faulted")
                failure.leaseAccepted = accepted
                reply((try? JSONEncoder().encode(failure)) ?? Data(), nil)
            }
        }
    }

    func request(_ data: Data, withReply reply: @escaping @Sendable (Data) -> Void) {
        queue.async {
            let response: HelperResponse
            do {
                guard !self.cancellation.isCancelled, data.count <= 8192 else { throw HelperFailure("tunnel_request_invalid") }
                let request = try DecodedHelperRequest(data: data).request
                switch request.action {
                case "status":
                    let state = self.lease?.active == true ? "running" : (self.lease?.hasInstalledState == true ? "faulted" : "idle")
                    var status = HelperResponse(state: state)
                    status.supportsTunnelDescriptor = true
                    status.supportsTunnelIPv6Address = true
                    response = status
                case "activate-tunnel":
                    guard let lease = self.lease,
                          let expected = self.sessionToken,
                          let provided = request.sessionToken.flatMap(UUID.init(uuidString:)),
                          expected == provided else { throw HelperFailure("session_token_invalid") }
                    try lease.activate(cancelled: { self.cancellation.isCancelled })
                    response = HelperResponse(state: "running")
                case "stop":
                    try self.restore()
                    response = HelperResponse(state: "stopped")
                case "cleanup-status":
                    response = self.recovery.status(request.sessionToken, owner: self.owner)
                default: throw HelperFailure("unsupported_helper_action")
                }
            } catch {
                response = HelperResponse(success: false, code: (error as? HelperFailure)?.description ?? "helper_operation_failed", state: "faulted")
            }
            reply((try? JSONEncoder().encode(response)) ?? Data())
        }
    }

    private func restore() throws {
        guard let token = sessionToken else { return }
        try lease?.restore()
        lease = nil
        try recovery.finish(token.uuidString, confirmed: true, owner: owner)
        limiter.release(slot)
        sessionToken = nil
        ownsLease.withLock { $0 = false }
    }

    func stopAndWait() -> Bool {
        cancellation.cancel()
        return queue.sync {
            do {
                try restore()
                return true
            } catch {
                let code = (error as? HelperFailure)?.description ?? String(describing: error)
                Self.logger.error("Session restore failed; retaining lease for retry: \(code, privacy: .public)")
                return false
            }
        }
    }
}

final class ListenerDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private static let maxConcurrentSessions = 32
    let signing: SigningPolicy
    let limiter = SlotLimiter(capacity: 1)
    let cleanup = SessionCleanupCoordinator()
    let recovery: SessionRecoveryStore
    private let lock = NSLock()
    private var sessions: [UUID: SessionEndpoint] = [:]
    private var disconnected = Set<UUID>()
    private var stopping = false
    private var idleExit: DispatchWorkItem?
    init(signing: SigningPolicy) throws {
        guard geteuid() == 0 else { throw HelperFailure("root_daemon_required") }
        self.signing = signing
        let executable = try ExecutableLocation.current()
        let macOSDir = executable.deletingLastPathComponent()
        let contentsDir = macOSDir.deletingLastPathComponent()
        let bundle = contentsDir.deletingLastPathComponent()
        guard bundle.pathExtension == "app",
              contentsDir.lastPathComponent == "Contents",
              macOSDir.lastPathComponent == "MacOS",
              executable.lastPathComponent == "V2rayMHelper" else {
            throw HelperFailure("signed_app_bundle_required")
        }
        recovery = try SessionRecoveryStore(directory: URL(fileURLWithPath: "/private/var/db/" + HelperIdentity.service))
        super.init()
    }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(signing.requirement(identifiers: [HelperIdentity.app]))
        let id = UUID()
        lock.lock()
        guard !stopping, sessions.count < Self.maxConcurrentSessions else { lock.unlock(); return false }
        let endpoint = SessionEndpoint(limiter: limiter, recovery: recovery, owner: connection.effectiveUserIdentifier)
        idleExit?.cancel()
        idleExit = nil
        sessions[id] = endpoint
        lock.unlock()
        connection.exportedInterface = NSXPCInterface(with: TunHelperProtocol.self)
        connection.exportedObject = endpoint
        connection.invalidationHandler = { [weak self] in
            guard let self else { return }
            self.disconnect(id: id, endpoint: endpoint)
        }
        connection.interruptionHandler = { [weak connection] in
            connection?.invalidate()
        }
        connection.resume()
        return true
    }
    private func disconnect(id: UUID, endpoint: SessionEndpoint) {
        lock.lock()
        let firstDisconnect = disconnected.insert(id).inserted
        lock.unlock()
        guard firstDisconnect else { return }
        endpoint.cancellation.cancel()
        cleanup.disconnect(id: id, cleanup: { endpoint.stopAndWait() }) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.sessions.removeValue(forKey: id)
            self.disconnected.remove(id)
            if self.sessions.isEmpty && !self.stopping {
                self.idleExit?.cancel()
                let item = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    self.lock.lock()
                    let idle = self.sessions.isEmpty && !self.stopping
                    if idle { self.stopping = true }
                    self.lock.unlock()
                    if idle { exit(0) }
                }
                self.idleExit = item
                DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: item)
            }
            self.lock.unlock()
        }
    }
    func shutdown() -> Bool? {
        lock.lock()
        if stopping {
            lock.unlock()
            return nil
        }
        stopping = true
        idleExit?.cancel()
        idleExit = nil
        let all = Array(sessions.values)
        lock.unlock()
        for endpoint in all { endpoint.cancellation.cancel() }
        let leased = all.filter(\.hasActiveLease)
        let active = leased.isEmpty ? all : leased
        let clean = SessionShutdownCoordinator.stop(active.map { endpoint in { endpoint.stopAndWait() } })
        if clean {
            lock.lock()
            sessions.removeAll()
            disconnected.removeAll()
            lock.unlock()
        }
        // Unfinished leases retain their descriptors and pending route deletions for retry.
        return clean
    }
}

do {
    let delegate = try ListenerDelegate(signing: SigningPolicy())
    let listener = NSXPCListener(machServiceName: HelperIdentity.service)
    listener.delegate = delegate
    listener.resume()
    let shutdownQueue = DispatchQueue(label: "v2rayM.tun.shutdown")
    let signals = [SIGTERM, SIGINT].map { value -> DispatchSourceSignal in
        signal(value, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: value, queue: shutdownQueue)
        source.setEventHandler {
            guard let clean = delegate.shutdown() else { return }
            if clean { exit(0) }
            Logger(subsystem: HelperIdentity.service, category: "shutdown")
                .error("Helper shutdown deadline exceeded; network recovery is unconfirmed. Remaining sessions retained until process exit.")
            fputs("V2rayMHelper: shutdown_cleanup_unconfirmed\n", stderr)
            exit(1)
        }
        source.resume()
        return source
    }
    withExtendedLifetime((delegate, signals)) { RunLoop.current.run() }
} catch {
    let failure = (error as? HelperFailure)?.description ?? "initialization_failed"
    Logger(subsystem: HelperIdentity.service, category: "startup")
        .error("Helper initialization failed: \(failure, privacy: .public)")
    fputs("V2rayMHelper: \(failure)\n", stderr)
    exit(78)
}
