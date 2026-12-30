import Darwin
import Foundation
import SQLite3

/// Atomic 0o600 file write avoiding world-readable windows before chmod.
enum PrivateFileWriter {
    static func write(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        let tmp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        var renamed = false
        do {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let count = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                    if count < 0 {
                        if errno == EINTR { continue }
                        throw CocoaError(.fileWriteUnknown)
                    }
                    written += count
                }
            }
            _ = fsync(fd)
            guard close(fd) == 0 else { throw CocoaError(.fileWriteUnknown) }
            guard rename(tmp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            renamed = true
        } catch {
            if !renamed { _ = unlink(tmp.path) }
            throw error
        }
    }
}

/// A short-lived connection sees the currently installed database after backup restore.
/// SQL is internal to the runtime. User data is passed exclusively through bindings.
final class RuntimeDatabase {
    enum Value: Hashable, Codable {
        case integer(Int64), real(Double), text(String), blob(Data), null
    }
    typealias Row = [String: Value]
    private let handle: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    final class PreparedStatement {
        private let statement: OpaquePointer
        private let parameterCount: Int
        private let columnNames: [String]

        fileprivate init(handle: OpaquePointer, sql: String) throws {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw ClientFailure("database_prepare_failed")
            }
            statement = stmt
            parameterCount = Int(sqlite3_bind_parameter_count(stmt))
            let columnCount = Int(sqlite3_column_count(stmt))
            columnNames = (0..<columnCount).map { String(cString: sqlite3_column_name(stmt, Int32($0))) }
        }

        deinit { sqlite3_finalize(statement) }

        func execute(_ parameters: [Value] = []) throws -> [Row] {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            guard parameters.count == parameterCount else { throw ClientFailure("database_parameters_invalid") }
            for (offset, value) in parameters.enumerated() {
                let index = Int32(offset + 1)
                let result: Int32
                switch value {
                case .null: result = sqlite3_bind_null(statement, index)
                case .integer(let n): result = sqlite3_bind_int64(statement, index, n)
                case .real(let x): result = sqlite3_bind_double(statement, index, x)
                case .text(let text):
                    result = sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), RuntimeDatabase.transient)
                case .blob(let data):
                    if data.isEmpty { result = sqlite3_bind_zeroblob(statement, index, 0) }
                    else {
                        result = data.withUnsafeBytes {
                            sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), RuntimeDatabase.transient)
                        }
                    }
                }
                guard result == SQLITE_OK else { throw ClientFailure("database_bind_failed") }
            }
            var rows: [Row] = []
            while true {
                switch sqlite3_step(statement) {
                case SQLITE_DONE: return rows
                case SQLITE_ROW:
                    var row: Row = Dictionary(minimumCapacity: columnNames.count)
                    for column in columnNames.indices {
                        let index = Int32(column)
                        let name = columnNames[column]
                        switch sqlite3_column_type(statement, index) {
                        case SQLITE_INTEGER: row[name] = .integer(sqlite3_column_int64(statement, index))
                        case SQLITE_FLOAT: row[name] = .real(sqlite3_column_double(statement, index))
                        case SQLITE_TEXT:
                            if let pointer = sqlite3_column_text(statement, index) {
                                let bytes = UnsafeBufferPointer(start: pointer, count: Int(sqlite3_column_bytes(statement, index)))
                                row[name] = .text(String(decoding: bytes, as: UTF8.self))
                            } else {
                                row[name] = .text("")
                            }
                        case SQLITE_BLOB:
                            let bytes = sqlite3_column_blob(statement, index)
                            row[name] = .blob(bytes.map { Data(bytes: $0, count: Int(sqlite3_column_bytes(statement, index))) } ?? Data())
                        default: row[name] = .null
                        }
                    }
                    rows.append(row)
                default: throw ClientFailure("database_operation_failed")
                }
            }
        }
    }

    init(url: URL, writable: Bool = false, create: Bool = false, busyMilliseconds: Int32 = 3000) throws {
        var db: OpaquePointer?
        let mode = writable ? SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0) : SQLITE_OPEN_READONLY
        let result = sqlite3_open_v2(url.path, &db, mode, nil)
        guard result == SQLITE_OK, let db else {
            sqlite3_close(db)
            throw ClientFailure("database_open_failed")
        }
        handle = db
        sqlite3_busy_timeout(db, busyMilliseconds)
    }

    func backup(to destination: URL) throws {
        let copy = try RuntimeDatabase(url: destination, writable: true, create: true)
        guard let transfer = sqlite3_backup_init(copy.handle, "main", handle, "main") else {
            throw ClientFailure("backup_database_failed")
        }
        let deadline = ContinuousClock.now + .seconds(3)
        var status: Int32
        repeat {
            status = sqlite3_backup_step(transfer, -1)
            if status == SQLITE_BUSY || status == SQLITE_LOCKED {
                if ContinuousClock.now >= deadline { break }
                sqlite3_sleep(50)
            }
        } while status == SQLITE_BUSY || status == SQLITE_LOCKED
        let finished = sqlite3_backup_finish(transfer)
        guard status == SQLITE_DONE && finished == SQLITE_OK else { throw ClientFailure("backup_database_failed") }
        // The ZIP carries one database file. Force the snapshot out of WAL mode while
        // its writable connection is open so a read-only extractor never needs sidecars.
        let mode = try copy.query("PRAGMA journal_mode=DELETE")
        guard mode.first?["journal_mode"] == .text("delete") else { throw ClientFailure("backup_database_failed") }
    }

    deinit { sqlite3_close(handle) }

    func prepare(_ sql: String) throws -> PreparedStatement {
        try PreparedStatement(handle: handle, sql: sql)
    }

    func query(_ sql: String, _ parameters: [Value] = []) throws -> [Row] {
        try prepare(sql).execute(parameters)
    }

    func transaction<T>(writable: Bool = true, _ work: (RuntimeDatabase) throws -> T) throws -> T {
        _ = try query(writable ? "BEGIN IMMEDIATE" : "BEGIN")
        do {
            let result = try work(self)
            _ = try query("COMMIT")
            return result
        } catch {
            _ = try? query("ROLLBACK")
            throw error
        }
    }
}

extension Dictionary where Key == String, Value == RuntimeDatabase.Value {
    func string(_ column: String) -> String {
        switch self[column] {
        case .text(let value): return value
        case .integer(let value): return String(value)
        case .real(let value): return String(format: "%.0f", value)
        default: return ""
        }
    }

    func optionalString(_ column: String) -> String? {
        switch self[column] {
        case .none, .null, .blob: return nil
        default: return string(column)
        }
    }

    func int(_ column: String) -> Int {
        switch self[column] {
        case .integer(let value): return Int(clamping: value)
        case .real(let value): return Int(value)
        case .text(let value): return Int(value) ?? 0
        default: return 0
        }
    }

    func optionalInt(_ column: String) -> Int? {
        switch self[column] {
        case .integer(let value): return Int(clamping: value)
        case .real(let value): return Int(value)
        case .text(let value): return Int(value)
        default: return nil
        }
    }

    func int64(_ column: String) -> Int64 {
        switch self[column] {
        case .integer(let value): return value
        case .real(let value): return Int64(value)
        case .text(let value): return Int64(value) ?? 0
        default: return 0
        }
    }

    func double(_ column: String) -> Double {
        switch self[column] {
        case .real(let value): return value
        case .integer(let value): return Double(value)
        case .text(let value): return Double(value) ?? 0
        default: return 0
        }
    }
}

public actor NativeConfigurationStore {
    struct GraphStampCache {
        var stamp: CatalogCache.Stamp?
        var generation: UInt64 = 0
    }
    var statusCache = StatusCache()
    var catalogCache = CatalogCache()
    var graphStampCache = GraphStampCache()
    var protectedImportFiles = Set<String>()
    var recoveredTraffic = [TrafficBatch]()
    var pendingTraffic = TrafficBatch()
    var lastPrunedMonthStart: Int64?
    let databaseURL: URL

    public init(dataDirectory: URL) {
        databaseURL = dataDirectory.appendingPathComponent("guiConfigs/guiNDB.db")
    }

    public func prepareDatabase() throws {
        let directory = databaseURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let db = try RuntimeDatabase(url: databaseURL, writable: true, create: true)
        try db.installSchema()
    }

    public func routingProfiles() throws -> [RoutingProfile] {
        let db = try RuntimeDatabase(url: databaseURL)
        return try db.query("SELECT Id, Remarks, IsActive FROM RoutingItem ORDER BY Sort").map { row in
            guard case let .text(id) = row["Id"] else { throw ClientFailure("routing_id_missing") }
            return RoutingProfile(id: id, remarks: row.string("Remarks"), isActive: row["IsActive"] == .integer(1))
        }
    }

    public func profileDocument(id: String) throws -> SettingsValue {
        let db = try RuntimeDatabase(url: databaseURL)
        guard let row = try db.query("SELECT * FROM ProfileItem WHERE IndexId = ?", [.text(id)]).first else {
            throw ClientFailure("profile_not_found")
        }
        return Self.nodeDocument(from: row)
    }

    func profileDocuments(ids: [String]) throws -> [String: SettingsValue] {
        let wanted = Array(Set(ids.filter { !$0.isEmpty }))
        guard !wanted.isEmpty else { return [:] }
        let db = try RuntimeDatabase(url: databaseURL)
        var result = [String: SettingsValue](minimumCapacity: wanted.count)
        for start in stride(from: 0, to: wanted.count, by: 500) {
            let chunk = Array(wanted[start..<min(start + 500, wanted.count)])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            for row in try db.query("SELECT * FROM ProfileItem WHERE IndexId IN (\(placeholders))", chunk.map(RuntimeDatabase.Value.text)) {
                let id = row.string("IndexId")
                if !id.isEmpty { result[id] = Self.nodeDocument(from: row) }
            }
        }
        return result
    }

    static func nodeDocument(from row: RuntimeDatabase.Row) -> SettingsValue {
        var fields: [String: SettingsValue] = Dictionary(minimumCapacity: row.count)
        for (column, value) in row {
            let key = column.prefix(1).lowercased() + column.dropFirst()
            switch value {
            case .null: fields[key] = .null
            case .text(let text): fields[key] = .string(text)
            case .integer(let number):
                if column == "ConfigType", let name = NodeKind(rawValue: number)?.canonicalName { fields[key] = .string(name) }
                else if column == "CoreType", number == 2 { fields[key] = .string("xray") }
                else if ["MuxEnabled", "DisplayLog", "IsSub"].contains(column) { fields[key] = .bool(number != 0) }
                else { fields[key] = Double(exactly: number).map(SettingsValue.number) ?? .integer64(number) }
            case .real(let number): fields[key] = .number(number)
            case .blob: continue // Unexposed opaque fields stay in the original row.
            }
        }
        return .object(fields)
    }
}
