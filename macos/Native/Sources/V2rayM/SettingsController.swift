import Darwin
import Foundation
import V2rayMKit

extension AppModel {
    func profileDocument(id: String) async throws -> SettingsValue {
        guard ready, let api else { throw ClientFailure("backend_exited") }
        return try await api.profileDocument(id: id)
    }

    func exportBackup(to destination: URL) async throws {
        _ = try await settingsWrite { api in
            let data = try await api.exportBackup()
            try await Task.detached {
                let directory = destination.deletingLastPathComponent()
                let temp = directory.appendingPathComponent(".v2raym-backup-" + UUID().uuidString)
                let fd = open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard fd >= 0 else { throw ClientFailure("backup_create_failed") }
                let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                var committed = false
                defer {
                    try? handle.close()
                    if !committed { try? FileManager.default.removeItem(at: temp) }
                }
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
                guard rename(temp.path, destination.path) == 0 else { throw ClientFailure("backup_create_failed") }
                committed = true
            }.value
        }
    }

    func restoreBackup(from file: URL) async throws {
        _ = try await settingsWrite { api in
            let bytes = try await Task.detached {
                let limit = 64 * 1024 * 1024
                let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true,
                      let size = info.fileSize, (1...limit).contains(size) else {
                    throw ClientFailure("backup_archive_invalid")
                }
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                let data = try handle.read(upToCount: limit + 1) ?? Data()
                guard (1...limit).contains(data.count) else { throw ClientFailure("backup_archive_invalid") }
                return data
            }.value
            try await api.restoreBackup(bytes)
        }
    }

    func settingsRead(_ read: (any NativeAPI) async throws -> SettingsValue) async throws -> SettingsValue {
        guard ready, let api else { throw ClientFailure("backend_exited") }
        return try await read(api)
    }

    @discardableResult func saveProfile(id: String, original: SettingsValue, edited: SettingsValue) async throws -> SettingsValue {
        try await settingsWrite { api in
            try await api.saveProfile(id: id, original: original, edited: edited)
        }
    }

    @discardableResult func settingsWrite<T>(_ write: @escaping (any NativeAPI) async throws -> T) async throws -> T {
        guard canMutate, let api else { throw ClientFailure("operation_in_progress") }
        connection.invalidateObservations()
        busy = true
        defer { busy = false }
        var response: T?
        let task = Task {
            do {
                _ = try await NativeCommandService().execute({
                    response = .some(try await write(api))
                }, runtime: CommandAdapter(self), allowDeferredRetry: false)
            } catch {
                guard response != nil else { throw error }
                // The write was acknowledged. A subsequent observation/proxy
                // synchronization failure must not turn a create into a retry.
                self.error = "已保存，但状态同步失败：" + error.localizedDescription
            }
        }
        settingsOperation = task
        defer { settingsOperation = nil }
        try await task.value
        guard let response else { throw ClientFailure("response_missing") }
        return response
    }
}
