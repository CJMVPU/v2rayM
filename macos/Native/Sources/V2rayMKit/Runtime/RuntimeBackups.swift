import Foundation
import V2rayMApplication
import V2rayMDomain

extension NativeRuntimeHost {
    private func restoreArchive(_ file: URL, scratch: URL) async throws -> SettingsValue {
        let restore = NativeBackupRestore(data: dataDirectory)
        guard tasks.regionTask == nil, tasks.updateTask == nil, tasks.speedTest == nil, tasks.subscriptionUpdate == nil else { throw ClientFailure("operation_in_progress") }
        let intent = NativeBackupRestore.Intent(id: UUID(), runningNode: serving?.id)
        do { try restore.prepare(file) }
        catch {
            if try restore.readIntent() == nil { try? restore.cleanup() }
            throw error
        }
        let backups = dataDirectory.appendingPathComponent("guiBackups")
        let safety = backups.appendingPathComponent("before-restore-" + intent.id.uuidString + ".zip")
        var journalWritten = false, oldStopped = false
        do {
            try NativeBackupArchive.privateDirectory(backups)
            try Task.checkCancellation()
            try restore.begin(intent)
            journalWritten = true
            if serving != nil { try await disconnect(); oldStopped = true }
            // Snapshot only after the sampler has handed its final interval to
            // the store. A failure here follows the same rollback as a failed swap.
            try Task.checkCancellation()
            do { try await store.createBackup(in: scratch, at: safety, forLocalRollback: true) }
            catch is CancellationError { throw CancellationError() }
            catch let error as ClientFailure where error.code == "statistics_write_pending" { throw error }
            catch { throw ClientFailure("backup_safety_copy_failed") }
            try Task.checkCancellation()
            try restore.buildCandidate()
            let candidateStore = NativeConfigurationStore(dataDirectory: restore.staging)
            try await candidateStore.initializeRuntimeStore()
            try Task.checkCancellation()
            try restore.activate(intent)
            if oldStopped { try await launchSelected() }
            try restore.finish()
            return .object(["safetyBackup": .string(safety.lastPathComponent), "restartRequired": .bool(false)])
        } catch {
            let cause = error
            if journalWritten {
                do {
                    try await Task {
                        if oldStopped && self.serving != nil { try await self.disconnect() }
                        try restore.undoSwap(intent)
                        if oldStopped, let id = intent.runningNode { try await self.launchSelected(id: id) }
                        try restore.finish()
                    }.value
                } catch let rollback {
                    throw ClientFailure((cause as? ClientFailure)?.code ?? (rollback as? ClientFailure)?.code ?? "runtime_cleanup_failed",
                                        cause.localizedDescription + " · " + rollback.localizedDescription)
                }
            } else { try? restore.cleanup() }
            throw cause
        }
    }

    private func withBackupArchive<T>(_ work: (URL, URL) async throws -> T) async throws -> T {
        try await mutate("backup") {
            let scratch = dataDirectory.appendingPathComponent("guiTemps/backup-" + UUID().uuidString)
            try NativeBackupArchive.privateDirectory(scratch)
            defer { try? FileManager.default.removeItem(at: scratch) }
            return try await work(scratch, scratch.appendingPathComponent("backup.zip"))
        }
    }

    public func exportBackup() async throws -> Data {
        try requireActive()
        return try await withBackupArchive { scratch, file in
            try await store.createBackup(in: scratch, at: file)
            return try Data(contentsOf: file)
        }
    }

    @discardableResult public func restoreBackup(_ data: Data) async throws -> SettingsValue {
        try requireActive()
        return try await withBackupArchive { scratch, file in
            guard (1...NativeBackupArchive.limit).contains(data.count) else { throw ClientFailure("backup_archive_invalid") }
            try data.write(to: file)
            return try await restoreArchive(file, scratch: scratch)
        }
    }

    public func checkWebDAV() async throws {
        try await mutate("backup") { try await NativeWebDAV(settings: store.readSettings()).probe() }
    }

    public func uploadBackup() async throws {
        try requireActive()
        try await withBackupArchive { scratch, file in
            let dav = try await NativeWebDAV(settings: store.readSettings())
            try await store.createBackup(in: scratch, at: file)
            try await dav.upload(file)
        }
    }

    @discardableResult public func restoreWebDAVBackup() async throws -> SettingsValue {
        try requireActive()
        return try await withBackupArchive { scratch, file in
            try await NativeWebDAV(settings: store.readSettings()).download(to: file)
            return try await restoreArchive(file, scratch: scratch)
        }
    }
}
