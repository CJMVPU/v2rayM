import XCTest
import Foundation
import Combine
import SwiftUI
import AppKit
@testable import V2rayMKit
@testable import V2rayM

actor RuntimeFixtureAPI: NativeAPI, TransportMaintenance {
    private var maintenanceID: UUID?
    private(set) var wakeDrains = 0
    private(set) var healthReads = 0
    private var testing = false
    func setSpeedTesting(_ value: Bool) { testing = value }
    func enableDrain() { maintenanceID = UUID() }
    func restartForHealth(session: UUID) async throws { try await restartCore() }
    func maintainTransport(session: UUID, wake: Bool) async -> TransportMaintenanceResult {
        guard maintenanceID == session else { return .staleSession }
        if testing { return .busy }
        if wake { wakeDrains += 1 } else { healthReads += 1 }
        return .healthy
    }
    enum Call { case status, metadata, observations, routes, deletion, initialLogs }
    var requestCounts: [Call: Int] = [:]
    var logBatch: [LogEntry] = []
    var sampleProfiles = false
    var selectedID = "fixture"
    var runningID = "fixture"
    var deletionReplacement: String?
    func prepareDeletion(replacement: String?) { deletionReplacement = replacement }
    func restartFixture(at date: String) { startedAt = date }
    func selectFixture(_ id: String) { selectedID = id; sampleProfiles = true }
    func setLogHosts(_ values: [String]) {
        logBatch = values.enumerated().map { index, host in
            LogEntry(timestamp: index == 0 ? "2026-11-24T00:00:00Z" : "2026-11-25T00:00:00Z", source: "core",
                     message: "from app accepted tcp:" + host + ":443 [socks >> proxy]", sequence: Int64(index + 1))
        }
    }
    func count(_ path: Call) -> Int { requestCounts[path] ?? 0 }
    var running = false
    var faulted = false
    var failNextStart = false
    var reuseRunningCore = false
    var proxyPort = 10808
    var statusReads = 0
    var stopErrors = [Error]()
    var stopCalls = 0
    var failTunRead = false
    var tunEnabled = false
    var failures = Set<Call>()
    var holdNextRoutes = false
    var routesHeld: CheckedContinuation<Void, Never>?
    func holdRoutes() { holdNextRoutes = true }
    func routesAreHeld() -> Bool { routesHeld != nil }
    func releaseRoutes() { routesHeld?.resume(); routesHeld = nil }
    var starts = 0
    var restarts = 0
    var startedAt = "2026-10-24T10:00:00Z"
    var loseRestartResponse = false
    var tasks: [String] = []
    var updatePhase: String?
    var geoSubmissions: [Bool?] = []
    var failGeoProgress = false
    func setGeoProgressFailure(_ value: Bool) { failGeoProgress = value }
    func submitGeoUpdate(useProxy: Bool?) { geoSubmissions.append(useProxy) }
    func geoUpdateProgress() throws -> ModuleUpdateProgress? {
        if failGeoProgress { throw ClientFailure("fixture_observation_failed") }
        guard let phase = updatePhase else { return nil }
        return ModuleUpdateProgress(phase: phase, isComplete: phase != "downloading",
                                    success: phase == "completed")
    }
    func setUpdatePhase(_ phase: String) {
        updatePhase = phase
        tasks = phase == "downloading" ? ["geo-update"] : []
    }
    var holdNextStatus = false
    var held: CheckedContinuation<RuntimeStatus, Never>?
    var heldData: RuntimeStatus?
    var holdNextRestart = false
    var restartHeld: CheckedContinuation<Void, Never>?
    var holdNextStart = false
    var startHeld: CheckedContinuation<Void, Never>?
    var freshTunReads = 0
    var losePostRestartObservation = false
    func loseObservationAfterRestart() { losePostRestartObservation = true }
    func holdRestart() { holdNextRestart = true }
    func restartIsHeld() -> Bool { restartHeld != nil }
    func releaseRestart() { restartHeld?.resume(); restartHeld = nil }
    func holdStart() { holdNextStart = true }
    func startIsHeld() -> Bool { startHeld != nil }
    func releaseStart() { startHeld?.resume(); startHeld = nil }
    func failStops(with errors: [Error]) { stopErrors = errors }
    func failTunObservation() { failTunRead = true }
    func fail(_ path: Call) { failures.insert(path) }
    func recover(_ path: Call) { failures.remove(path) }
    func faultCore() { running = false; faulted = true }
    func failStartOnce() { failNextStart = true }
    func reuseLiveCoreOnStart() { reuseRunningCore = true }
    func changeProxyPort(_ port: Int) { proxyPort = port }
    func activeOperations() -> [String] { tasks }
    func setTasks(_ values: [String]) { tasks = values }
    func holdStatus() { holdNextStatus = true }
    func statusIsHeld() -> Bool { held != nil }
    func releaseStatus() { held?.resume(returning: heldData!); held = nil; heldData = nil }
    func loseNextRestartResponse() { loseRestartResponse = true }
    private func record(_ call: Call) throws {
        requestCounts[call, default: 0] += 1
        if failures.contains(call) { throw ClientFailure("fixture_observation_failed") }
    }

    func runtimeStatus() async throws -> RuntimeStatus {
        try record(.status)
        statusReads += 1
        var result = RuntimeStatus(coreRunning: running, currentProfileId: selectedID, runningProfileId: runningID,
                                   coreStartedAt: startedAt, xrayAvailable: true,
                                   runtimeState: running ? "running" : faulted ? "faulted" : "stopped", runningProxyPort: proxyPort)
        result.coreSessionID = maintenanceID
        guard holdNextStatus else { return result }
        holdNextStatus = false
        heldData = result
        return await withCheckedContinuation { held = $0 }
    }

    func profileMetadata() throws -> [Profile] {
        try record(.metadata)
        return sampleProfiles ? ["first", "second"].map { id in
            Profile(indexId: id, remarks: id, protocol: "vless", address: id + ".invalid", port: 443,
                    network: "raw", coreType: "xray", delay: 0, isCurrent: false, canTest: true)
        } : []
    }

    func profileObservations() throws -> [ProfileObservation] {
        try record(.observations)
        return sampleProfiles ? [ProfileObservation(indexId: "first", delay: 10, totalUp: 100, totalDown: 50)] : []
    }

    func logTail(after: Int64, limit: Int) throws -> LogTail {
        if after == 0 { try record(.initialLogs) }
        return LogTail(items: after == 0 ? logBatch : [], latestSequence: Int64(logBatch.count), generation: 0)
    }

    func routingProfiles() async throws -> [RoutingProfile] {
        if holdNextRoutes {
            holdNextRoutes = false
            await withCheckedContinuation { routesHeld = $0 }
        }
        try record(.routes)
        return []
    }

    func deleteProfiles(_ ids: [String]) throws -> ProfileRemovalResult {
        try record(.deletion)
        let wasRunning = running
        selectedID = deletionReplacement ?? ""
        runningID = selectedID
        running = wasRunning && deletionReplacement != nil
        if running { proxyPort += 1 }
        return ProfileRemovalResult(deleted: ids.count, coreRestarted: wasRunning && running, stoppedServing: wasRunning && !running)
    }

    func saveRoute(id: String?, _ input: SettingsValue) -> String { id ?? "created-id" }
    func tunStatus(_ mode: TunStatusReadMode) throws -> MacTunStatus {
        if mode == .fresh {
            freshTunReads += 1
            if losePostRestartObservation && restarts > 0 {
                losePostRestartObservation = false
                throw URLError(.timedOut)
            }
        } else if failTunRead { throw URLError(.timedOut) }
        return MacTunStatus(platformSupported: true, helperAvailable: true, helperCode: "ok", helperState: "ready",
                            enabled: tunEnabled, supportedCores: ["xray"], coreSource: "fixture",
                            runtimeState: running ? "running" : faulted ? "faulted" : "stopped",
                            privilegedCoreProcessIds: tunEnabled && running ? [42] : [])
    }
    func setTunEnabled(_ enabled: Bool) { tunEnabled = enabled }
    var failRestart = false
    func setRestartFailure(_ value: Bool) { failRestart = value }
    func restartCore() async throws {
        if failRestart { throw ClientFailure("fixture_observation_failed") }
        restarts += 1; running = true; startedAt = "2026-10-24T10:00:0\(restarts)Z"
        if holdNextRestart {
            holdNextRestart = false
            await withCheckedContinuation { restartHeld = $0 }
        }
        if loseRestartResponse { loseRestartResponse = false; throw URLError(.timedOut) }
    }
    func startCore() async throws {
        if failNextStart { failNextStart = false; throw ClientFailure("core_start_failed") }
        if running && reuseRunningCore { return }
        starts += 1; running = true; startedAt = "start-\(starts)"
        if holdNextStart {
            holdNextStart = false
            await withCheckedContinuation { startHeld = $0 }
        }
    }
    func stopCore() throws {
        stopCalls += 1
        if !stopErrors.isEmpty { throw stopErrors.removeFirst() }
        running = false; faulted = false
    }
    func proxyConnection() -> ProxyConnection { ProxyConnection(running: running, port: proxyPort) }
}
extension RuntimeFixtureAPI {
    func profileDocument(id: String) throws -> SettingsValue { throw ClientFailure("unexpected_fixture_call") }
    func saveProfile(id: String, original: SettingsValue, edited: SettingsValue) throws -> SettingsValue { throw ClientFailure("unexpected_fixture_call") }
    func settings() throws -> SettingsValue { throw ClientFailure("unexpected_fixture_call") }
    func settingsSection(_ section: NativeSettingsSection) throws -> SettingsValue { throw ClientFailure("unexpected_fixture_call") }
    func saveSettings(_ section: NativeSettingsSection, _ input: SettingsValue) throws { throw ClientFailure("unexpected_fixture_call") }
    func editorResource(_ resource: NativeEditorResource) throws -> SettingsValue { throw ClientFailure("unexpected_fixture_call") }
    func configurationProfiles(_ kind: CoreConfigurationProfile) throws -> SettingsValue { throw ClientFailure("unexpected_fixture_call") }
    func saveConfigurationProfile(_ kind: CoreConfigurationProfile, _ input: SettingsValue) throws { throw ClientFailure("unexpected_fixture_call") }
    func applyRegion(_ name: String) throws { throw ClientFailure("unexpected_fixture_call") }
    func routeDocuments() -> SettingsValue { .array([]) }
    func routingRules(id: String) throws -> SettingsValue { throw ClientFailure("unexpected_fixture_call") }
    func activateRoute(_ id: String) throws { throw ClientFailure("unexpected_fixture_call") }
    func deleteRoute(_ id: String) throws { throw ClientFailure("unexpected_fixture_call") }
    func importRoutes() throws { throw ClientFailure("unexpected_fixture_call") }
    func selectProfile(_ id: String, connect: Bool) throws { throw ClientFailure("unexpected_fixture_call") }
    func importProfiles(_ content: String, group: String?, isSubscription: Bool) throws -> Int { throw ClientFailure("unexpected_fixture_call") }
    func testLatency(_ id: String) throws { throw ClientFailure("unexpected_fixture_call") }
    func exportBackup() throws -> Data { throw ClientFailure("unexpected_fixture_call") }
    func restoreBackup(_ data: Data) throws -> SettingsValue { throw ClientFailure("unexpected_fixture_call") }
    func checkWebDAV() throws { throw ClientFailure("unexpected_fixture_call") }
    func uploadBackup() throws { throw ClientFailure("unexpected_fixture_call") }
    func restoreWebDAVBackup() throws -> SettingsValue { throw ClientFailure("unexpected_fixture_call") }
}

actor RuntimeFixtureBackend: NativeBackend {
    let api: RuntimeFixtureAPI
    var isRunning = true
    var holdStart = false
    var startHeld: CheckedContinuation<Void, Never>?
    var stops = 0
    func suspendStart() { holdStart = true }
    func startIsHeld() -> Bool { startHeld != nil }
    func releaseStart() { startHeld?.resume(); startHeld = nil }
    init(_ api: RuntimeFixtureAPI) { self.api = api }
    func startClient() async -> any NativeAPI {
        if holdStart { await withCheckedContinuation { startHeld = $0 } }
        isRunning = true
        return api
    }
    func stop() { stops += 1; isRunning = false }
}
actor RuntimeFixtureProxy: NativeProxy {
    var isEnabled = false
    var needsRecovery = false
    var restores = 0
    var boundPort: Int?
    var takenOver = false
    func takeOver() { takenOver = true }
    func enableProxy(endpoints: ProxyEndpoints) { isEnabled = true; boundPort = endpoints.preferredPort }
    func restoreProxy() { restores += 1; isEnabled = false }
    func restore() -> Bool { restores += 1; isEnabled = false; return false }
    func rebind(endpoints: ProxyEndpoints) throws {
        if takenOver { takenOver = false; isEnabled = false; throw ClientFailure("proxy_changed") }
        guard isEnabled else { throw ClientFailure("proxy_recovery") }
        boundPort = endpoints.preferredPort
    }
}
final class RuntimeFixtureClock: NativeClock, @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 100)
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return date }
    func advance(_ seconds: Double) { lock.lock(); date = date.addingTimeInterval(seconds); lock.unlock() }
    func sleep(seconds: Double) async throws { try await Task.sleep(for: .seconds(3600)) }
}
@MainActor final class RuntimeFixtureNetwork: NetworkEvents {
    var displaysAsleep = false
    var sleep: ((Bool) -> Void)?
    var change: ((Bool) -> Void)?
    var resume: (() -> Void)?
    func observe(sleep: @escaping @MainActor @Sendable (Bool) -> Void, change: @escaping @MainActor @Sendable (Bool) -> Void,
                 resume: @escaping @MainActor @Sendable () -> Void) {
        self.sleep = sleep; self.change = change; self.resume = resume
    }
}

actor HeldConnectionBatch: RecentConnectionParsing {
    private var continuation: CheckedContinuation<Void, Never>?
    private var first = true
    var held: Bool { continuation != nil }
    func recent(_ entries: ArraySlice<LogEntry>, since start: Date) async -> [RecentConnection] {
        if first {
            first = false
            await withCheckedContinuation { continuation = $0 }
        }
        return RecentConnection.recent(entries, previous: [], since: start)
    }
    func release() { continuation?.resume(); continuation = nil }
}

