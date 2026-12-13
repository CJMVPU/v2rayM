import Darwin
import Foundation

/// File replacement (restore/rollback) changes the inode. In-place edits and
/// SQLite WAL writes change the timestamps even when the length stays fixed.
struct FileRevision: Equatable {
    let device: dev_t
    let inode: ino_t
    let size, modified, changed: Int64

    init?(_ url: URL) {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        device = st.st_dev
        inode = st.st_ino
        size = st.st_size
        modified = Int64(st.st_mtimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_mtimespec.tv_nsec)
        changed = Int64(st.st_ctimespec.tv_sec) &* 1_000_000_000 &+ Int64(st.st_ctimespec.tv_nsec)
    }
}

struct RuntimeSnapshot: Sendable {
    let settings: SettingsValue
    let name: String?
}

struct StatusCache {
    var settings: (FileRevision, SettingsValue)?
    var selection: (id: String, revisions: [FileRevision?], name: String)?
    var decodes = 0, queries = 0
}

extension NativeConfigurationStore {
    func statusSettings() throws -> SettingsValue {
        let revision = FileRevision(settingsURL)
        if let cached = statusCache.settings, cached.0 == revision { return cached.1 }
        let settings = try readSettings()
        statusCache.decodes += 1
        statusCache.settings = revision.map { ($0, settings) }
        return settings
    }

    func statusSnapshot() throws -> RuntimeSnapshot {
        let settings = try statusSettings()
        let id = settings["IndexId"].text
        guard !id.isEmpty else { return RuntimeSnapshot(settings: settings, name: nil) }
        let revisions = [FileRevision(databaseURL), FileRevision(URL(fileURLWithPath: databaseURL.path + "-wal"))]
        if let cached = statusCache.selection, cached.id == id, revisions[0] != nil, cached.revisions == revisions {
            return RuntimeSnapshot(settings: settings, name: cached.name)
        }
        let db = try RuntimeDatabase(url: databaseURL)
        statusCache.queries += 1
        guard let row = try db.query("SELECT Remarks FROM ProfileItem WHERE IndexId = ?", [.text(id)]).first else {
            throw ClientFailure("profile_not_found")
        }
        let name: String
        if case let .text(text) = row["Remarks"] { name = text } else { name = "" }
        statusCache.selection = (id, revisions, name)
        return RuntimeSnapshot(settings: settings, name: name)
    }
}
