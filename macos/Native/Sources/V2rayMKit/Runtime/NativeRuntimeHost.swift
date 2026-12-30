import Foundation
import Darwin
import TunShared
import V2rayMApplication
import V2rayMDomain

/// The application owns its SQLite store, runtime state and forwarding engine directly.
/// The data-directory lock is shared with older releases during an upgrade or rollback.
public actor NativeRuntimeHost: NativeBackend, NativeAPI, TransportMaintenance {
    let store: NativeConfigurationStore
    private let bundle: URL
    var embedded: EmbeddedXray?
    var bundledXrayVersion: String?
    var cleanupPending = false

    func loadEmbedded() throws -> EmbeddedXray {
        if let embedded { return embedded }
        do {
            let library = try EmbeddedXray(bundle: bundle)
            embedded = library
            return library
        } catch {
            bundledXrayVersion = nil
            throw error
        }
    }

    func collectCoreLogs() async {
        guard let embedded else { return }
        await embedded.drainLogs(into: history)
    }

    let helper: NativeHelperSession
    let history = NativeRuntimeLog()
    let dataDirectory: URL
    var geoAssets: NativeGeoAssets { NativeGeoAssets(dataDirectory: dataDirectory, bundled: assets) }
    let assets: URL
    let presetSources: [String: RegionalSources]
    private let automaticMaintenance: Bool
    var tasks = RuntimeTasks()
    var schedule = MaintenanceSchedule(start: Date())
    var subscriptionRetry = [String: Date]()
    let checkTunnelConflict: @Sendable () async throws -> Void
    let mayContactHelper: Bool
    private var lockFile: Int32 = -1
    var initialized = false
    var closing = false
    var geoTransferID: UUID?
    var latestGeoProgress: ModuleUpdateProgress?
    private var operationWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    var operation: String? {
        didSet {
            if operation == nil {
                for waiter in operationWaiters.values { waiter.yield(()) }
            }
        }
    }
    var serving: RuntimeSession?
    var transportHealth = TransportHealth()
    var healthEndpoint: String? { serving?.healthEndpoint }
    var maintaining: UUID?
    var healthRestarts = HealthRestartBudget()
    var trafficSampler: NativeTrafficSampler?
    var failure: String?
    var helperObservation = TunSessionObservation()

    var currentTunID: UUID? { serving.flatMap { $0.tun ? $0.sessionID : nil } }
    var runtimeFailure: String? { failure ?? helperObservation.failure(for: currentTunID) }
    var runtimeState: String { runtimeFailure != nil ? "faulted" : serving == nil ? "stopped" : "running" }
    public var isRunning: Bool { initialized }

    public init(bundle: URL = Bundle.main.bundleURL, dataDirectory: URL, mayContactHelper: Bool = true, automaticMaintenance: Bool = true,
                presetSources: [String: RegionalSources] = [:]) {
        self.init(bundle: bundle, dataDirectory: dataDirectory, mayContactHelper: mayContactHelper,
                  automaticMaintenance: automaticMaintenance, presetSources: presetSources, helper: NativeHelperSession())
    }

    init(bundle: URL = Bundle.main.bundleURL, dataDirectory: URL, mayContactHelper: Bool = true, automaticMaintenance: Bool = false,
         presetSources: [String: RegionalSources] = [:], helper: NativeHelperSession,
         checkTunnelConflict: @escaping @Sendable () async throws -> Void = { try await TunnelConflict.check() }) {
        self.bundle = bundle
        bundledXrayVersion = EmbeddedXray.bundledVersion(in: bundle)
        self.presetSources = presetSources
        self.automaticMaintenance = automaticMaintenance
        self.dataDirectory = dataDirectory
        self.mayContactHelper = mayContactHelper
        assets = bundle.appendingPathComponent("Contents/Resources/Backend/bin", isDirectory: true)
        store = NativeConfigurationStore(dataDirectory: dataDirectory)
        self.helper = helper
        self.checkTunnelConflict = checkTunnelConflict
    }

    public func startClient() async throws -> any NativeAPI {
        try await start()
        return self
    }

    public func start() async throws {
        if initialized && !closing { return }
        guard lockFile == -1, !closing else { throw ClientFailure("operation_in_progress") }
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Keep the historical lock filename so two app versions cannot write the same database.
        let url = dataDirectory.appendingPathComponent("v2rayN.WebAPI.instance.lock")
        let fd = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ClientFailure("database_open_failed") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw ClientFailure("runtime_data_in_use") }
        lockFile = fd
        operation = "startup"
        defer { operation = nil }
        do {
            let logs = dataDirectory.appendingPathComponent("guiLogs")
            if FileManager.default.fileExists(atPath: logs.path), bundledXrayVersion != nil {
                do { try await loadEmbedded().maintainLogDirectory(logs) }
                catch { history.append(source: "runtime", lines: ["日志目录清理失败"]) }
            }
            let restore = NativeBackupRestore(data: dataDirectory)
            let intent = try restore.readIntent()
            if let intent { try restore.undoSwap(intent) } else { try restore.cleanup() }
            let interruptedNode = try await store.interruptedRegionalNode()
            try await store.initializeRuntimeStore(keepRecoveryJournal: interruptedNode != nil)
            if !(await store.recoverTraffic()) {
                history.append(source: "runtime", lines: ["[Warning] 未能恢复全部流量统计，请检查磁盘或数据库状态"])
            }
            if let interruptedNode {
                try await launchSelected(id: interruptedNode)
                try await store.finishEdit()
            }
            try geoAssets.cleanUnused()
            if let intent {
                if let id = intent.runningNode { try await launchSelected(id: id) }
                try restore.finish()
            }
            initialized = true
            if automaticMaintenance {
                schedule = MaintenanceSchedule(start: Date())
                tasks.maintenance = Task { [weak self] in
                    while !Task.isCancelled {
                        guard let delay = await self?.runMaintenance() else { return }
                        do { try await Task.sleep(for: .seconds(delay), clock: .continuous) } catch { return }
                    }
                }
            }
            history.append(source: "runtime", lines: ["原生运行服务已就绪"])
        } catch {
            let startupError = error
            // Recovery may have already opened a listener or acquired a TUN lease.
            // Keep the instance lock until cleanup succeeds; stop() can retry it.
            if serving != nil || cleanupPending {
                do { try await disconnect() }
                catch {
                    throw ClientFailure((error as? ClientFailure)?.code ?? "runtime_cleanup_failed",
                                        startupError.localizedDescription + " · " + error.localizedDescription)
                }
            }
            close(fd)
            lockFile = -1
            throw startupError
        }
    }

    deinit {
        if lockFile >= 0 { close(lockFile) }
    }

    public func stop() async throws {
        guard lockFile != -1 else { return }
        guard !closing else { throw ClientFailure("operation_in_progress") }
        closing = true
        defer { closing = false }
        for waiter in operationWaiters.values { waiter.yield(()); waiter.finish() }
        operationWaiters.removeAll()
        await tasks.cancelAndDrain()
        tasks = RuntimeTasks()
        subscriptionRetry.removeAll()
        try await waitForIdleOperation(stopOnClosing: false)
        try await disconnect()
        initialized = false
        if lockFile >= 0 { close(lockFile); lockFile = -1 }
    }

    func requireActive() throws {
        guard initialized, !closing else { throw ClientFailure("backend_exited") }
    }

    public func activeOperations() throws -> [String] {
        try requireActive()
        var active: [String] = []
        if let operation { active.append(operation) }
        if tasks.subscriptionUpdate != nil { active.append("subscription-update") }
        if tasks.speedTest != nil { active.append("speedtest") }
        if tasks.updateTask != nil { active.append("geo-update") }
        if tasks.regionTask != nil { active.append("regional-preset") }
        return active
    }

    private func waitForIdleOperation(stopOnClosing: Bool, timeout: Duration? = nil) async throws {
        guard operation != nil, !(stopOnClosing && closing) else { return }
        let id = UUID()
        let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        operationWaiters[id] = signal
        let deadline = timeout.map { limit in
            Task {
                try await Task.sleep(for: limit)
                signal.finish()
            }
        }
        defer {
            deadline?.cancel()
            signal.finish()
            operationWaiters.removeValue(forKey: id)
        }
        await withTaskCancellationHandler {
            for await _ in changes {
                if operation == nil || (stopOnClosing && closing) { break }
            }
        } onCancel: {
            signal.finish()
        }
        try Task.checkCancellation()
    }

    func mutate<T>(_ name: String, waitingForGeoActivation onWait: (() -> Void)? = nil,
                           _ work: () async throws -> T) async throws -> T {
        if let onWait, operation != nil, !closing {
            onWait()
            // A settings edit can still be waiting for its own remote source. Do not
            // block it, poll the actor, or leave a manual update pending forever.
            try await waitForIdleOperation(stopOnClosing: true, timeout: .seconds(120))
            guard operation == nil || closing else {
                throw ClientFailure("geo_activation_timeout", "等待当前操作结束超时，请稍后更新")
            }
        }
        try requireActive()
        guard operation == nil else { throw ClientFailure("operation_in_progress") }
        operation = name
        defer { operation = nil }
        return try await work()
    }
}
