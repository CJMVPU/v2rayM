import Foundation

enum NativeMaintenance {
    /// Old releases accumulate top-level test files, logs and temporary downloads.
    /// Active core configurations live below their private per-session directories.
    static func clean(in root: URL, now: Date) throws {
        let fm = FileManager.default
        for (name, hours, contains) in [("binConfigs", 1, "Test"), ("guiTemps", 168, "")] {
            let dir = root.appendingPathComponent(name)
            guard fm.fileExists(atPath: dir.path), try dir.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { continue }
            let deadline = now.addingTimeInterval(-Double(hours * 3600))
            for file in try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey,.isSymbolicLinkKey,.contentModificationDateKey]) {
                let filename = file.lastPathComponent
                if !contains.isEmpty && !filename.contains(contains) { continue }
                if ["native-xray.log","native-presocks.log"].contains(filename) { continue }
                let info = try file.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.contentModificationDateKey])
                guard info.isSymbolicLink != true, let date = info.contentModificationDate, date < deadline else { continue }
                if info.isRegularFile == true {
                    try fm.removeItem(at: file)
                } else if name == "guiTemps", filename.hasPrefix("backup-"),
                          let id = UUID(uuidString: String(filename.dropFirst(7))), filename == "backup-" + id.uuidString,
                          try file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true,
                          try fm.contentsOfDirectory(atPath: file.path).allSatisfy({ ["guiConfigs", "backup.zip"].contains($0) }),
                          try NativeBackupRestore(data: root).readIntent() == nil {
                    // Only reap our own interrupted export workspaces. Restore
                    // staging and user safety archives live outside this scope.
                    try fm.removeItem(at: file)
                }
            }
        }
    }
}

extension NativeConfigurationStore {
    /// Native edits commit immediately. Checkpoint already committed WAL pages on the legacy save cadence.
    func checkpoint() throws {
        _ = try RuntimeDatabase(url: databaseURL, writable: true).query("PRAGMA wal_checkpoint(PASSIVE)")
    }
}
