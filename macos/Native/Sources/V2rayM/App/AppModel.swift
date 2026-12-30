import SwiftUI
import AppKit
import ServiceManagement
import V2rayMKit

@MainActor final class AppModel: ObservableObject {
    let dashboard = DashboardMonitor()
    @Published var homeRequest = 0
    var lastStatusRefresh: Date?
    let telemetry = RuntimeTelemetry()
    var status: RuntimeStatus? {
        get { telemetry.status }
        set {
            var before = telemetry.status; before?.traffic = nil
            var after = newValue; after?.traffic = nil
            if before != after {
                objectWillChange.send()
                dashboard.synchronize(with: newValue)
            }
            if telemetry.status != newValue { telemetry.status = newValue }
        }
    }
    var trafficTrend: TrafficTrend { telemetry.trend }
    let profileState = ProfileListObservation()
    var profiles: [Profile] {
        get { profileState.profiles }
        set { if profileState.profiles != newValue { profileState.profiles = newValue } }
    }
    let logState = LogObservation()
    var logs: [LogEntry] { get { logState.snapshot().0 } set { logState.entries = newValue } }
    @Published var routes: [RoutingProfile] = []
    @Published var operations: [String] = []
    let moduleObservation = ModuleObservation()
    var moduleProgress: ModuleUpdateProgress? {
        get { moduleObservation.progress }
        set { if moduleObservation.progress != newValue { moduleObservation.progress = newValue } }
    }
    @Published var moduleUpdateActive = false {
        didSet {
            guard moduleUpdateActive != oldValue else { return }
            if moduleUpdateActive { startModuleProgressPolling() } else { stopModuleProgressPolling() }
        }
    }
    var moduleUpdateError: String? {
        get { moduleObservation.error }
        set { if moduleObservation.error != newValue { moduleObservation.error = newValue } }
    }
    var logBuffer = RollingLogBuffer()
    var logCursor: Int64 = 0
    var logGeneration: Int64?
    var profileRefresh = ProfileRefresh()
    var updateStarting = false
    var mutationGeneration: Int { connection.revision }
    @Published var ready = false
    @Published var busy = false
    @Published var connecting = false
    @Published var systemProxyEnabled = false
    @Published var proxyNeedsRecovery = false
    @Published var tun: MacTunStatus?
    let notices = NoticeObservation()
    var message: String? {
        get { notices.message }
        set { if notices.message != newValue { notices.message = newValue } }
    }
    var error: String? {
        get { notices.error }
        set { if notices.error != newValue { notices.error = newValue } }
    }
    @Published var connection = ConnectionCoordinator()
    @Published var observationErrors: [String: String] = [:]
    var networkRecovery: NetworkRecovery { connection.recovery }
    var desiredMode: ProxyMode { connection.desiredMode }
    let lifecycle: any NetworkEvents
    let clock: any NativeClock
    let checkTunnel: @Sendable () async throws -> Void
    let observations: ObservationScheduler
    let connectionParser: any RecentConnectionParsing
    @Published var pendingDisconnect = false
    var disconnectRetryAt = Date.distantPast
    var recoveringInFlight = false
    enum SleepState { case awake, sleeping, backgroundWake }
    var sleepState = SleepState.awake
    var sleeping: Bool { sleepState != .awake }
    var sleepDetector = NetworkSleepDetector()
    var wakeGeneration: Int?
    var healthRestart: (generation: Int, session: UUID)?
    var lastWakeAt: Date?
    var networkAvailable = true
    private var networkObserved = false
    var proxyRequested: Bool { connection.requested }
    var polling: Task<Void, Never>?
    var moduleProgressPolling: Task<Void, Never>?
    var operation: Task<Void, Never>?
    var settingsOperation: Task<Void, Error>?
    var startupOperation: Task<Void, Error>?
    var shuttingDown = false
    var api: (any NativeAPI)?
    let backend: any NativeBackend
    let proxy: any NativeProxy
    let dataDirectory: URL
    init(backend: (any NativeBackend)? = nil, proxy: (any NativeProxy)? = nil,
         clock: any NativeClock = SystemNativeClock(), network: (any NetworkEvents)? = nil,
         dataDirectory: URL? = nil,
         connectionParser: any RecentConnectionParsing = RecentConnectionParser(),
         checkTunnel: @escaping @Sendable () async throws -> Void = { try await TunnelConflict.check() }) {
        let arguments = CommandLine.arguments
        func argument(_ name: String) -> String? {
            guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        self.dataDirectory = dataDirectory ?? argument("--data-directory").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/v2rayM")
        self.backend = backend ?? NativeRuntimeHost(dataDirectory: self.dataDirectory)
        self.proxy = proxy ?? SystemProxyController(dataDirectory: self.dataDirectory)
        self.checkTunnel = checkTunnel
        self.connectionParser = connectionParser
        self.clock = clock; observations = ObservationScheduler(clock: clock)
        lifecycle = network ?? NetworkLifecycle()
        lifecycle.observe(sleep: { [weak self] asleep in
            guard let self else { return }
            if asleep && self.sleepState == .sleeping { return }
            if !asleep && !self.sleeping, let lastWakeAt = self.lastWakeAt {
                let elapsed = self.clock.now().timeIntervalSince(lastWakeAt)
                if elapsed >= 0 && elapsed < 5 { return }
            }
            if asleep {
                self.sleepState = .sleeping
                self.beginWakeRecovery()
            } else {
                self.recordSystemWake()
            }
        }, change: { [weak self] available in
            guard let self else { return }
            let shouldRecover = self.networkObserved || !available
            self.networkObserved = true
            self.networkAvailable = available
            if shouldRecover { self.beginNetworkRecovery(restart: true) }
        }, resume: { [weak self] in
            guard let self else { return }
            // A visible/session wake also releases the sleep gate if macOS did
            // not deliver didWake. Plain display wake only probes health.
            let missedSystemWake = self.sleeping
            self.sleepState = .awake
            if missedSystemWake { self.lastWakeAt = self.clock.now() }
            if missedSystemWake { self.beginWakeRecovery() }
            else { self.beginNetworkRecovery(restart: false) }
        })
    }

    func waitForObservations() async { await observations.waitUntilIdle() }
    func waitForOperation() async { await operation?.value }
    var canMutate: Bool { ready && !busy && !moduleUpdateActive && !shuttingDown && !pendingDisconnect }
    var hasSelectedProfile: Bool { status?.currentProfileId?.isEmpty == false || !profiles.isEmpty }
    func reconcileModeFailure(_ error: Error) async {
        if let failure = error as? ProxyModeFailure {
            systemProxyEnabled = failure.systemProxyEnabled
            proxyNeedsRecovery = await proxy.needsRecovery
        }
    }
    func canToggle(_ mode: ProxyMode) -> Bool {
        ready && !moduleUpdateActive && !shuttingDown && !pendingDisconnect &&
            (!busy || (recoveringInFlight && networkRecovery.active && desiredMode == mode))
    }
    func run(_ action: @escaping (any NativeAPI) async throws -> Void, success: String? = nil, finishingDisconnect: Bool = false) {
        guard (canMutate || (finishingDisconnect && ready && !busy && !moduleUpdateActive && !shuttingDown)), let api else { return }
        connection.invalidateObservations()
        busy = true; error = nil; message = nil
        operation = Task {
            defer { busy = false }
            do {
                let result = try await NativeCommandService().execute({ try await action(api) },
                    runtime: CommandAdapter(self), finishingDisconnect: finishingDisconnect)
                if result == .completed { message = success }
            } catch { self.error = error.localizedDescription }
        }
    }

    func displayStatus(at now: Date) -> DashboardStatus {
        DashboardStatus.resolve(ready: ready, updating: moduleUpdateActive,
            busy: busy || pendingDisconnect, recovery: proxyNeedsRecovery, state: status,
            tunRunning: tun?.isRunning == true, systemProxy: systemProxyEnabled,
            lastRefresh: lastStatusRefresh, now: now, reconnecting: networkRecovery.active)
    }
    var proxyRunning: Bool { ready && status?.coreRunning == true && (systemProxyEnabled || tun?.isRunning == true) }
    var proxyDescription: String {
        if !proxyRunning { return status?.runtimeState == "faulted" ? "代理连接失败" : "代理已关闭" }
        return (tun?.isRunning == true ? "TUN" : "系统代理") + " · " + (status?.runningProfileName ?? "已连接")
    }
    func select(_ profile: Profile) {
        run({ [self] api in
            if proxyRunning { try await TunModeChange.checkBeforeConnecting(backend: api, checkOtherTunnel: checkTunnel) }
            try await api.selectProfile(profile.id, connect: proxyRunning)
        }, success: "已选择：\(profile.remarks)")
    }

    func toggleProxy(_ enabled: Bool) { setProxyMode(enabled ? .system : .off) }
    func toggleTun(_ enabled: Bool) { setProxyMode(enabled ? .tun : .off) }
    func authorizeTun() {
        run({ [self] api in
            let plistName = "io.github.CJMVPU.v2rayM.tun-helper.plist"
            @Sendable func daemonStatus() async -> SMAppService.Status {
                await Task.detached(priority: .userInitiated) {
                    SMAppService.daemon(plistName: plistName).status
                }.value
            }
            @Sendable func registerDaemon() async throws {
                try await Task.detached(priority: .userInitiated) {
                    try SMAppService.daemon(plistName: plistName).register()
                }.value
            }
            func verify() async throws -> MacTunStatus {
                try await api.tunStatus(.verifyHelper)
            }
            if await daemonStatus() == .enabled {
                let current = try await verify()
                tun = current
                if current.helperAvailable { return }
                guard current.helperCode == "helper_protocol_mismatch" else { throw ClientFailure(current.helperCode) }
                try await checkTunnel()
                try await SMAppService.daemon(plistName: plistName).unregister()
            }
            if await daemonStatus() != .requiresApproval {
                do { try await registerDaemon() }
                catch { guard await daemonStatus() == .requiresApproval else { throw error } }
            }
            let currentStatus = await daemonStatus()
            if currentStatus == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
                throw ClientFailure("tun_approval_required")
            }
            guard currentStatus == .enabled else { throw ClientFailure("mac_tun_helper_unavailable") }
            let current = try await verify()
            tun = current
            guard current.helperAvailable else { throw ClientFailure(current.helperCode) }
        }, success: "TUN 后台服务已就绪，可以开启 TUN")
    }
    func openTunApproval() { SMAppService.openSystemSettingsLoginItems() }
    func recoverProxy() {
        guard !busy, !moduleUpdateActive, !shuttingDown else { return }
        connection.invalidateObservations()
        busy = true; error = nil
        operation = Task {
            defer { busy = false }
            do { try await restoreProxy() }
            catch { self.error = error.localizedDescription }
        }
    }

    func importNodes(_ content: String) async throws {
        try await settingsWrite { api in
            try await api.importProfiles(content, group: "", isSubscription: false)
        }
        message = "节点已导入"
    }
    func deleteProfile(_ item: Profile) {
        run { [self] api in
            let removal = try await api.deleteProfiles([item.id])
            if removal.stoppedServing {
                let wasTun = desiredMode == .tun || tun?.enabled == true
                connection.request(.off)
                var cleanupError: Error?
                if systemProxyEnabled {
                    do { try await restoreProxy() }
                    catch { cleanupError = error }
                }
                if wasTun {
                    do { try await api.setTunEnabled(false) }
                    catch { if cleanupError == nil { cleanupError = error } }
                }
                if let cleanupError {
                    if NetworkRecovery.isTransient(cleanupError) {
                        pendingDisconnect = true
                        disconnectRetryAt = clock.now().addingTimeInterval(2)
                        observationErrors["disconnect"] = cleanupError.localizedDescription
                    }
                    throw cleanupError
                }
            }
        }
    }
    func updateGeoFiles(useProxy: Bool? = nil) {
        guard canMutate, let api else { return }
        connection.invalidateObservations()
        error = nil; message = nil
        moduleUpdateError = nil; moduleProgress = nil
        moduleUpdateActive = true; updateStarting = true
        operation = Task {
            do {
                try await NativeModuleUpdateService().submit(to: api, useProxy: useProxy)
                updateStarting = false
                _ = await observeAfterCommand()
            } catch {
                updateStarting = false
                moduleUpdateError = error.localizedDescription
                moduleUpdateActive = false
            }
        }
    }
}
