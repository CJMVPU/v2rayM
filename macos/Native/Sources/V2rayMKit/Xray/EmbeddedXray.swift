import Darwin
import Foundation
import TunShared

/// Go installs process-wide runtime handlers. The successfully loaded image must stay
/// mapped after a proxy session closes; individual sessions can be stopped and restarted.
public actor EmbeddedXray {
    private typealias Version = @Sendable @convention(c) () -> UnsafeMutablePointer<CChar>?
    private typealias ValidateGeo = @Sendable @convention(c) (UnsafePointer<UInt8>?, Int, Int32) -> UnsafeMutablePointer<CChar>?
    private typealias Start = @Sendable @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>?, UnsafePointer<CChar>, Int32, Int32) -> UnsafeMutablePointer<CChar>?
    private typealias Stop = @Sendable @convention(c) () -> UnsafeMutablePointer<CChar>?
    private typealias OpenProbe = @Sendable @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    private typealias MeasureProbe = @Sendable @convention(c) (UnsafePointer<CChar>, UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    private typealias CloseProbe = @Sendable @convention(c) (UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
    private typealias Release = @Sendable @convention(c) (UnsafeMutablePointer<CChar>) -> Void
    private typealias ReadTraffic = @Sendable @convention(c) (UnsafeMutablePointer<Int64>, Int32) -> Int32
    private typealias Health = @Sendable @convention(c) (Int32, UnsafePointer<CChar>?) -> UnsafeMutablePointer<CChar>?
    private let health: Health
    private let readTraffic: ReadTraffic
    private typealias Drain = @Sendable @convention(c) (UnsafeMutablePointer<Int32>) -> UnsafeMutablePointer<CChar>?
    private typealias MaintainLogs = @Sendable @convention(c) (UnsafePointer<CChar>) -> Int32
    private let drain: Drain
    private let maintainLogs: MaintainLogs
    private let validateGeo: ValidateGeo
    private let startInstance: Start
    private let stopInstance: Stop
    private let openProbe: OpenProbe
    private let measureProbe: MeasureProbe
    private let closeProbe: CloseProbe
    private let release: Release
    public nonisolated let version: String
    private var owner: UUID?
    public var running: Bool { owner != nil }
    public nonisolated var displayVersion: String? {
        Self.displayVersion(version)
    }
    nonisolated static func displayVersion(_ version: String) -> String? {
        let fields = version.split(whereSeparator: { $0.isWhitespace })
        guard fields.count > 1, fields[0] == "Xray",
              fields[1].wholeMatch(of: #/[0-9]+\.[0-9]+\.[0-9]+(?:[-+][A-Za-z0-9.-]+)?/#) != nil else { return nil }
        var version = String(fields[1])
        if let revision = fields.compactMap({ $0.firstMatch(of: #/-v2raym-darwin-bind([0-9]+)$/#)?.output.1 }).first {
            version += "（修复版 M\(revision)）"
        }
        return version
    }
    /// The signed resource is produced alongside the library from the same pinned inputs.
    /// Reading it does not initialize Go. Actual use still requires loading every ABI symbol.
    nonisolated static func bundledVersion(in bundle: URL) -> String? {
        struct Receipt: Decodable {
            struct Inputs: Decodable { let version: String; let buildMarker: String }
            let inputs: Inputs
        }
        let path = bundle.appendingPathComponent("Contents/Frameworks/libV2rayMXray.dylib")
        let receipt = bundle.appendingPathComponent("Contents/Resources/Xray/library-build.json")
        guard (try? path.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isReadableFile(atPath: path.path),
              let data = try? Data(contentsOf: receipt),
              let inputs = try? JSONDecoder().decode(Receipt.self, from: data).inputs else { return nil }
        return displayVersion("Xray " + inputs.version + " " + inputs.buildMarker)
    }

    func transportSample(for session: UUID, flags: Int32 = 0, endpoint: String? = nil) -> TransportSample? {
        guard owner == session, !Task.isCancelled else { return nil }
        let output = endpoint.map { value in value.withCString { health(flags, $0) } } ?? health(flags, nil)
        guard let output else { return nil }
        defer { release(output) }
        return try? JSONDecoder().decode(TransportSample.self, from: Data(bytes: output, count: strlen(output)))
    }

    func trafficKiB(for session: UUID) -> [Int64]? {
        guard owner == session else { return nil }
        var counts = [Int64](repeating: 0, count: 4)
        let ok = counts.withUnsafeMutableBufferPointer { buffer in readTraffic(buffer.baseAddress!, Int32(buffer.count)) }
        return ok == 1 ? counts.map { $0 / 1024 } : nil
    }

    // The pinned core includes the entire PSK list in this diagnostic. Discard that
    // diagnostic even for file-backed configurations, including embedded newlines.
    nonisolated static func safeDiagnostic(_ message: String) -> String {
        if message.contains("shadowsocks_2022: invalid key:") { return "Shadowsocks 2022 密钥格式或长度无效。" }
        return message
    }

    func maintainLogDirectory(_ url: URL) throws {
        guard maintainLogs(url.path) == 1 else { throw ClientFailure("log_maintenance_failed") }
    }

    // Assign log sequence numbers on the same actor as stop/start. A delayed
    // drain cannot append the old session's lines past the next session cursor.
    func drainLogs(into history: NativeRuntimeLog) {
        history.append(source: "core", lines: drainLogs())
    }

    private func drainLogs() -> [String] {
        var length: Int32 = 0
        guard let result = drain(&length) else { return [] }
        defer { release(result) }
        guard length > 0, length <= 8_050_000 else { return [] }
        let bytes = UnsafeRawBufferPointer(start: result, count: Int(length))
        var offset = 0, lines: [String] = []
        while offset + 4 <= bytes.count {
            let size = Int(UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
            offset += 4
            guard offset + size <= bytes.count else { break }
            lines.append(Self.safeDiagnostic(String(decoding: bytes[offset..<(offset + size)], as: UTF8.self)))
            offset += size
        }
        return lines
    }

    public init(bundle: URL) throws {
        let url = bundle.appendingPathComponent("Contents/Frameworks/libV2rayMXray.dylib")
        guard let image = dlopen(url.path, RTLD_LOCAL | RTLD_NOW) else { throw ClientFailure("core_library_missing") }
        func symbol<T>(_ name: String, _ type: T.Type) throws -> T {
            guard let address = dlsym(image, name) else { throw ClientFailure("core_library_invalid") }
            return unsafeBitCast(address, to: type)
        }
        let versionFunction = try symbol("V2rayMCoreVersion", Version.self)
        validateGeo = try symbol("V2rayMCoreValidateGeo", ValidateGeo.self)
        health = try symbol("V2rayMCoreHealth", Health.self)
        readTraffic = try symbol("V2rayMCoreTraffic", ReadTraffic.self)
        drain = try symbol("V2rayMCoreDrainLogFrames", Drain.self)
        maintainLogs = try symbol("V2rayMCoreMaintainLogs", MaintainLogs.self)
        startInstance = try symbol("V2rayMCoreStartLogged", Start.self)
        stopInstance = try symbol("V2rayMCoreStop", Stop.self)
        openProbe = try symbol("V2rayMCoreOpenProbe", OpenProbe.self)
        measureProbe = try symbol("V2rayMCoreMeasureProbe", MeasureProbe.self)
        closeProbe = try symbol("V2rayMCoreCloseProbe", CloseProbe.self)
        release = try symbol("V2rayMCoreFree", Release.self)
        guard let result = versionFunction() else { throw ClientFailure("core_library_invalid") }
        version = String(cString: result)
        release(result)
    }

    /// Stateless protobuf validation runs off the actor and cooperative thread pool
    /// so heavy Geo DAT scans never stall live traffic or log reads.
    nonisolated func validateGeoDirectory(_ directory: URL) async throws {
        let validate = validateGeo, free = release
        for name in NativeGeoAssets.names {
            try Task.checkCancellation()
            let file = directory.appendingPathComponent(name + ".dat")
            let isSite: Int32 = name == "geosite" ? 1 : 0
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
                        guard (1...HelperContract.resourceBytes).contains(bytes.count) else {
                            throw ClientFailure("geo_file_invalid")
                        }
                        let error = bytes.withUnsafeBytes { buffer in
                            validate(buffer.bindMemory(to: UInt8.self).baseAddress, bytes.count, isSite)
                        }
                        if let error {
                            defer { free(error) }
                            throw ClientFailure("geo_file_invalid", String(cString: error))
                        }
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
        try Task.checkCancellation()
    }

    public func start(config: SettingsValue, assets: URL, tunnel: FileHandle? = nil, sessionID: UUID = UUID(), custom: SettingsValue? = nil, displayLogs: Bool = true) throws {
        guard !running else { throw ClientFailure("operation_in_progress") }
        let error: UnsafeMutablePointer<CChar>?
        if let custom {
            guard tunnel == nil else { throw ClientFailure("mac_tun_generated_core_required") }
            error = startInstance(try config.json(), try custom.json(), assets.path, -1, displayLogs ? 1 : 0)
        } else {
            error = startInstance(try config.json(), nil, assets.path, tunnel?.fileDescriptor ?? -1, displayLogs ? 1 : 0)
        }
        if let error {
            defer { release(error) }
            throw ClientFailure("core_start_failed", Self.safeDiagnostic(String(cString: error)))
        }
        owner = sessionID
    }

    func stop(ifOwnedBy id: UUID) throws {
        if owner == id { try stop() }
    }

    nonisolated func measure(id: UUID, configuration: SettingsValue, assets: URL, request: SettingsValue) async throws -> SettingsValue {
        let key = id.uuidString, input = try request.json(), configJSON = try configuration.json(), assetsPath = assets.path
        try Task.checkCancellation()
        // Run open/measure/close off the actor and cooperative pool so concurrent probes
        // never stall live traffic counters or log draining.
        let open = openProbe, measure = measureProbe, close = closeProbe, free = release
        let openError: String? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                guard let error = open(key, configJSON, assetsPath) else { continuation.resume(returning: nil); return }
                defer { free(error) }
                continuation.resume(returning: Self.safeDiagnostic(String(cString: error)))
            }
        }
        if let openError {
            throw ClientFailure("speedtest_invalid_profile", openError)
        }
        let output: String? = await withTaskCancellationHandler { @Sendable in
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    guard let bytes = measure(key, input) else { continuation.resume(returning: nil); return }
                    let value = String(cString: bytes)
                    free(bytes)
                    continuation.resume(returning: value)
                }
            }
        } onCancel: {
            DispatchQueue.global(qos: .utility).async { if let error = close(key) { free(error) } }
        }
        let closeError: String? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                guard let error = close(key) else { continuation.resume(returning: nil); return }
                defer { free(error) }
                continuation.resume(returning: String(cString: error))
            }
        }
        if let closeError {
            throw ClientFailure("speedtest_stop_failed", closeError)
        }
        try Task.checkCancellation()
        guard let output else { return .object(["delay": .number(-1)]) }
        return try SettingsValue.parse(output)
    }

    public func stop() throws {
        guard running else { return }
        if let error = stopInstance() {
            defer { release(error) }
            throw ClientFailure("core_stop_failed", String(cString: error))
        }
        owner = nil
    }
}
