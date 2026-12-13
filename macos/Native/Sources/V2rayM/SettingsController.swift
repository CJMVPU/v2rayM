import SwiftUI
import AppKit
import ServiceManagement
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
                try data.write(to: destination, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            }.value
        }
    }

    func restoreBackup(from file: URL) async throws {
        _ = try await settingsWrite { api in
            let bytes = try await Task.detached {
                guard let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, (1...64 * 1024 * 1024).contains(size) else {
                    throw ClientFailure("backup_archive_invalid")
                }
                return try Data(contentsOf: file, options: .mappedIfSafe)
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
        guard ready, !busy, !moduleUpdateActive, !shuttingDown, !pendingDisconnect, let api else { throw ClientFailure("operation_in_progress") }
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
