import os
import Foundation
import Darwin
import TunShared

/// One XPC connection owns one Core. There is no API accepting a PID to kill.
public final class TunSession {
    private let lock = NSLock()
    private let id = UUID()
    private let limiter: SlotLimiter
    private let prepare: (HelperRequest) throws -> PreparedLaunch
    private let launch: (PreparedLaunch, @escaping @Sendable (String) -> Void) throws -> ManagedCore
    private let network: any ManagedTunNetwork
    private var cleanupFailure: String?
    private var core: ManagedCore?
    private var prepared: PreparedLaunch?
    private var state = "idle"
    private var forced = false
    // Resource cleanup and evidence of graceful core exit are independent.
    // Retrying DNS/directory cleanup must never turn a previously observed crash
    // into a successful stop merely because the process is no longer running.
    private enum ExitEvidence { case notStarted, running, graceful, unconfirmed }
    private var exitEvidence = ExitEvidence.notStarted
    private let logs = OSAllocatedUnfairLock(initialState: BoundedCoreLogs())
    private let graceSeconds: TimeInterval

    public init(limiter: SlotLimiter, graceSeconds: TimeInterval = 8,
                network: any ManagedTunNetwork = TemporaryTunDNS(),
                prepare: @escaping (HelperRequest) throws -> PreparedLaunch,
                launch: @escaping (PreparedLaunch, @escaping @Sendable (String) -> Void) throws -> ManagedCore = { try NativeCore($0, log: $1) }) {
        self.limiter = limiter; self.prepare = prepare; self.launch = launch; self.graceSeconds = graceSeconds
        self.network = network
    }

    public func handle(_ data: Data) -> HelperResponse {
        do { return handle(try DecodedHelperRequest(data: data)) }
        catch {
            lock.lock(); defer { lock.unlock() }
            return HelperResponse(success: false,
                code: (error as? HelperFailure)?.description ?? "helper_operation_failed", state: state)
        }
    }

    public func handle(_ decoded: DecodedHelperRequest) -> HelperResponse {
        lock.lock(); defer { lock.unlock() }
        do {
            let request = decoded.request
            refreshExited()
            switch request.action {
            case "status": break
            case "start":
                guard core == nil else { throw HelperFailure("session_already_running") }
                guard cleanupFailure == nil, exitEvidence != .unconfirmed else { throw HelperFailure("session_cleanup_unconfirmed") }
                guard limiter.acquire(id) else { throw HelperFailure("helper_busy") }
                do {
                    let prepared = try prepare(request)
                    self.prepared = prepared
                    core = try launch(prepared, { [logs] line in
                        logs.withLock { $0.append(String(line.prefix(16_384))) }
                    })
                    exitEvidence = .running
                    try network.install(prepared.tunDNS)
                    guard core?.isRunning == true else { throw HelperFailure("core_exited_during_start") }
                    state = "running"; forced = false; cleanupFailure = nil
                } catch {
                    stopLocked(); throw error
                }
            case "stop": stopLocked()
            default: throw HelperFailure("action_not_allowed")
            }
            return response()
        } catch {
            return HelperResponse(success: false,
                code: (error as? HelperFailure)?.description ?? "helper_operation_failed", state: state)
        }
    }

    @discardableResult public func disconnect(requireConfirmedRecovery: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        stopLocked()
        return core == nil && prepared == nil && cleanupFailure == nil && (!requireConfirmedRecovery || cleanupConfirmedLocked)
    }

    public var cleanupConfirmed: Bool {
        lock.lock(); defer { lock.unlock() }
        return cleanupConfirmedLocked
    }

    private var cleanupConfirmedLocked: Bool {
        core == nil && prepared == nil && cleanupFailure == nil && !forced
            && (exitEvidence == .notStarted || exitEvidence == .graceful)
    }

    private func recordExitedCore(_ core: ManagedCore) {
        guard exitEvidence == .running else { return }
        exitEvidence = core.exitCode == 0 && !forced ? .graceful : .unconfirmed
    }

    private func stopLocked() {
        // Return DNS to macOS before its TUN resolver is stopped.
        do { try network.restore(); cleanupFailure = nil }
        catch { cleanupFailure = "tun_dns_cleanup_failed"; state = "faulted"; return }
        guard let core else { cleanup(); return }
        guard core.isRunning else {
            recordExitedCore(core)
            cleanup()
            return
        }
        let terminationRequested = core.terminate()
        let deadline = ProcessInfo.processInfo.systemUptime + graceSeconds
        while core.isRunning && ProcessInfo.processInfo.systemUptime < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if core.isRunning {
            forced = true; exitEvidence = .unconfirmed; core.forceKill()
            let killDeadline = ProcessInfo.processInfo.systemUptime + 2
            while core.isRunning && ProcessInfo.processInfo.systemUptime < killDeadline { Thread.sleep(forTimeInterval: 0.05) }
        }
        if core.isRunning { state = "faulted"; return }
        if !forced {
            // The child can crash between isRunning and terminate's locked
            // reap. Even a successfully sent signal does not prove the final
            // exit was graceful (e.g. SIGSEGV racing with SIGTERM).
            exitEvidence = core.exitCode == 0 || (terminationRequested && core.exitSignal == SIGTERM)
                ? .graceful : .unconfirmed
        }
        cleanup()
    }

    private func refreshExited() {
        if let core, !core.isRunning {
            recordExitedCore(core)
            cleanup()
        }
    }

    private func cleanup() {
        do { try network.restore(); cleanupFailure = nil }
        catch { cleanupFailure = "tun_dns_cleanup_failed"; state = "faulted"; return }
        if let directory = prepared?.directory, FileManager.default.fileExists(atPath: directory.path) {
            do { try FileManager.default.removeItem(at: directory) }
            catch { cleanupFailure = "session_directory_cleanup_failed"; state = "faulted"; return }
        }
        prepared = nil; core = nil; limiter.release(id)
        state = cleanupConfirmedLocked ? "stopped" : "faulted"
    }

    private func response() -> HelperResponse {
        var result = HelperResponse(success: state != "faulted", code: cleanupFailure ?? (forced ? "forced_stop_cleanup_unconfirmed" : (state == "faulted" ? "core_failed" : "ok")), state: state)
        result.pid = core?.pid
        result.executablePath = prepared?.executable.path
        result.forced = forced
        result.logs = logs.withLock { $0.drain() }
        return result
    }
}
