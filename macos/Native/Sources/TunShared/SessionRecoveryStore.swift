import Darwin
import Foundation
import OSLog

/// Only the original caller and start token can obtain proof. Only completed
/// cleanups survive a daemon exit; losing a pending session never confirms it.
public final class SessionRecoveryStore {
    private static let logger = Logger(subsystem: HelperIdentity.service, category: "recovery")
    private struct Receipt: Codable {
        let token: UUID
        let owner: uid_t
        var confirmed: Bool?
    }

    private let lock = NSLock()
    private var receipts: [Receipt] = []
    private let capacity: Int
    private let directory: URL?

    public init(capacity: Int = 256) {
        self.capacity = capacity
        directory = nil
    }

    private static func openVerifiedDirectory(_ directory: URL) throws -> Int32 {
        let dirfd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirfd >= 0 else {
            throw HelperFailure(errno == ELOOP || errno == ENOTDIR ? "receipt_store_untrusted" : "receipt_store_unavailable")
        }
        var info = stat()
        guard fstat(dirfd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700 else {
            close(dirfd)
            throw HelperFailure("receipt_store_untrusted")
        }
        return dirfd
    }

    private static func readAll(fd: Int32, expectedMax: Int) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw HelperFailure("receipt_store_unavailable")
            }
            if count == 0 { break }
            if data.count + count > expectedMax { throw HelperFailure("receipt_store_untrusted") }
            data.append(buffer, count: count)
        }
        return data
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw HelperFailure("receipt_store_write_failed")
                }
                written += n
            }
        }
    }

    /// The daemon supplies a fixed directory under the root-owned /private/var/db.
    public init(directory: URL, capacity: Int = 256) throws {
        self.capacity = capacity
        if mkdir(directory.path, 0o700) != 0 && errno != EEXIST { throw HelperFailure("receipt_store_unavailable") }
        let dirfd = try Self.openVerifiedDirectory(directory)
        defer { close(dirfd) }
        self.directory = directory
        let fd = openat(dirfd, "completed.json", O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ENOENT { return }
            if err == ELOOP || err == EISDIR { throw HelperFailure("receipt_store_untrusted") }
            throw HelperFailure("receipt_store_unavailable")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == geteuid(),
              info.st_size >= 0, info.st_size <= 128 * 1024 else { throw HelperFailure("receipt_store_untrusted") }
        if (info.st_mode & 0o7777) != 0o600 {
            _ = fchmod(fd, 0o600)
        }
        let raw = try Self.readAll(fd: fd, expectedMax: 128 * 1024)
        do {
            let saved = try JSONDecoder().decode([Receipt].self, from: raw)
            guard saved.count <= capacity, saved.allSatisfy({ $0.confirmed == true }),
                  Set(saved.map(\.token)).count == saved.count else {
                throw HelperFailure("receipt_store_invalid")
            }
            receipts = saved
        } catch {
            // Preserve fail-closed semantics for untrusted permissions above, but quarantine
            // a truncated/corrupt JSON archive so power loss cannot brick daemon startup.
            Self.logger.error("Quarantining corrupt receipt archive; starting with empty receipt history")
            _ = renameat(dirfd, "completed.json", dirfd, "completed.json.corrupt")
            _ = fsync(dirfd)
            receipts = []
        }
    }

    private func persist(_ records: [Receipt]) throws {
        guard let directory else { return }
        let completed = records.filter { $0.confirmed == true }
        let data = try JSONEncoder().encode(completed)
        let dirfd = try Self.openVerifiedDirectory(directory)
        defer { close(dirfd) }
        let tmpName = ".completed-\(UUID().uuidString).tmp"
        let fd = openat(dirfd, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw HelperFailure("receipt_store_write_failed") }
        var unlinked = false
        do {
            try Self.writeAll(fd: fd, data: data)
            if fcntl(fd, F_FULLFSYNC) != 0 { _ = fsync(fd) }
            guard close(fd) == 0 else { throw HelperFailure("receipt_store_write_failed") }
            guard renameat(dirfd, tmpName, dirfd, "completed.json") == 0 else {
                throw HelperFailure("receipt_store_write_failed")
            }
            unlinked = true
            _ = fsync(dirfd)
        } catch {
            if !unlinked { _ = unlinkat(dirfd, tmpName, 0) }
            throw error
        }
    }

    public func begin(_ token: String?, owner: uid_t = geteuid()) throws -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let token = token.flatMap(UUID.init(uuidString:)), !receipts.contains(where: { $0.token == token }) else {
            return false
        }
        if receipts.count >= capacity {
            guard let index = receipts.firstIndex(where: { $0.confirmed != nil }) else { return false }
            var remaining = receipts
            let evicted = remaining.remove(at: index)
            // Do not admit a new lease until the previous proof is durably evicted.
            if evicted.confirmed == true { try persist(remaining) }
            receipts = remaining
        }
        receipts.append(Receipt(token: token, owner: owner, confirmed: nil))
        return true
    }

    /// Removes a pending receipt if tunnel creation fails before a lease is accepted.
    public func abortPending(_ token: String, owner: uid_t = geteuid()) {
        lock.lock(); defer { lock.unlock() }
        guard let token = UUID(uuidString: token) else { return }
        receipts.removeAll { $0.token == token && $0.owner == owner && $0.confirmed == nil }
    }

    public func finish(_ token: String, confirmed: Bool, owner: uid_t = geteuid()) throws {
        lock.lock(); defer { lock.unlock() }
        guard let token = UUID(uuidString: token),
              let index = receipts.firstIndex(where: { $0.token == token && $0.owner == owner && $0.confirmed == nil })
        else { return }
        var updated = receipts
        var completed = updated.remove(at: index)
        completed.confirmed = confirmed
        updated.append(completed)
        if confirmed { try persist(updated) }
        receipts = updated
    }

    public func status(_ token: String?, owner: uid_t = geteuid()) -> HelperResponse {
        lock.lock(); defer { lock.unlock() }
        guard let token = token.flatMap(UUID.init(uuidString:)),
              let record = receipts.first(where: { $0.token == token && $0.owner == owner }) else {
            return HelperResponse(success: false, code: "session_cleanup_unknown", state: "unavailable")
        }
        switch record.confirmed {
        case true: return HelperResponse(code: "session_cleanup_confirmed", state: "stopped")
        case false: return HelperResponse(success: false, code: "session_cleanup_unconfirmed", state: "faulted")
        default: return HelperResponse(success: false, code: "session_cleanup_pending", state: "stopping")
        }
    }
}
