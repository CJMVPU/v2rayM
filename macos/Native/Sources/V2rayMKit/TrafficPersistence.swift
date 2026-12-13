import Foundation

struct TrafficBatch: Codable {
    struct Entry: Codable {
        let node: String
        let day: Int64
        var up, down: Int64
    }
    private(set) var id = UUID()
    var entries: [Entry] = []

    mutating func add(_ entry: Entry) {
        if let i = entries.firstIndex(where: { $0.day == entry.day && $0.node == entry.node }) {
            entries[i].up += entry.up
            entries[i].down += entry.down
        } else { entries.append(entry) }
    }
}

extension NativeConfigurationStore {
    private var trafficJournal: URL {
        databaseURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("native-pending-traffic.json")
    }

    func recoverTraffic() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: trafficJournal.path) else { return true }
        do {
            let batches = try JSONDecoder().decode([TrafficBatch].self, from: Data(contentsOf: trafficJournal))
            guard batches.allSatisfy({ !$0.entries.isEmpty }) else { throw CocoaError(.fileReadCorruptFile) }
            recoveredTraffic = batches
            return flushTraffic()
        } catch {
            // Preserve unreadable input separately. It must not prevent a proxy startup.
            try? fm.moveItem(at: trafficJournal, to: trafficJournal.appendingPathExtension(UUID().uuidString))
            return false
        }
    }

    func enqueueTraffic(nodeID: String, up: Int64, down: Int64, date: Date) throws -> Bool {
        pendingTraffic.add(.init(node: nodeID, day: try Self.statisticsDayTicks(date), up: up, down: down))
        return flushTraffic()
    }

    /// A failed batch survives sampler replacement. The last receipt is written
    /// in the same transaction, so a crash before journal removal cannot double it.
    func flushTraffic() -> Bool {
        let batches = recoveredTraffic + (pendingTraffic.entries.isEmpty ? [] : [pendingTraffic])
        guard !batches.isEmpty else { return true }
        let fm = FileManager.default
        let journaled = fm.fileExists(atPath: trafficJournal.path) || !recoveredTraffic.isEmpty
        do {
            if journaled { try JSONEncoder().encode(batches).write(to: trafficJournal, options: .atomic) }
            try commitTraffic(batches, receipt: journaled)
            recoveredTraffic.removeAll()
            pendingTraffic = TrafficBatch()
            if journaled { try? fm.removeItem(at: trafficJournal) }
            return true
        } catch {
            // Keep the in-memory copy even if the filesystem itself is full.
            try? JSONEncoder().encode(batches).write(to: trafficJournal, options: .atomic)
            return false
        }
    }

    func addTraffic(nodeID: String, up: Int64, down: Int64, date: Date) throws {
        var batch = TrafficBatch()
        batch.add(.init(node: nodeID, day: try Self.statisticsDayTicks(date), up: up, down: down))
        try commitTraffic([batch], receipt: false)
    }

    private func commitTraffic(_ batches: [TrafficBatch], receipt: Bool) throws {
        guard let last = batches.last else { return }
        let stamp = catalogStamp()
        catalogCache.validate(stamp)
        let track = catalogCache.observations != nil && (try? statusSettings()["GuiItem"]["EnableStatistics"].flag) == true
        var updated = [(String, Int64, Int64)]()
        do {
            let db = try RuntimeDatabase(url: databaseURL, writable: true, busyMilliseconds: 100)
            try db.transaction { db in
                var outstanding = batches[...]
                if receipt {
                    _ = try db.query("CREATE TABLE IF NOT EXISTS NativeTrafficReceipt (Slot INTEGER PRIMARY KEY, Batch TEXT)")
                    // The recovered prefix may have committed before the crash.
                    // New samples always use a distinct ID even during a prolonged lock.
                    let previous = try db.query("SELECT Batch FROM NativeTrafficReceipt WHERE Slot=1").first?["Batch"]
                    if let i = batches.firstIndex(where: { .text($0.id.uuidString) == previous }) {
                        outstanding = batches.dropFirst(i + 1)
                    }
                    _ = try db.query("INSERT OR REPLACE INTO NativeTrafficReceipt VALUES (1, ?)", [.text(last.id.uuidString)])
                }
                for entry in outstanding.flatMap(\.entries).sorted(by: { $0.day < $1.day }) {
                    let row = try Self.increment(entry, db: db)
                    if track, case .integer(let up) = row?["TotalUp"], case .integer(let down) = row?["TotalDown"] {
                        updated.append((entry.node, up, down))
                    }
                }
            }
        }
        // A statistics-only commit need not rebuild thousands of unchanged nodes.
        if let stamp, let after = catalogStamp(), stamp.settings == after.settings,
           stamp.database.inode == after.database.inode {
            for (id, up, down) in updated { catalogCache.record(id: id, up: up, down: down) }
            catalogCache.stamp = after
        }
    }

    private static func increment(_ entry: TrafficBatch.Entry, db: RuntimeDatabase) throws -> RuntimeDatabase.Row? {
        let up = entry.up, down = entry.down
        return try db.query("""
            INSERT INTO ServerStatItem (IndexId, TotalUp, TotalDown, TodayUp, TodayDown, DateNow)
            SELECT IndexId, ?, ?, ?, ?, ? FROM ProfileItem WHERE IndexId=?
            ON CONFLICT(IndexId) DO UPDATE SET
                TotalUp=COALESCE(TotalUp,0)+excluded.TotalUp, TotalDown=COALESCE(TotalDown,0)+excluded.TotalDown,
                TodayUp=CASE WHEN DateNow>excluded.DateNow THEN TodayUp
                    WHEN DateNow=excluded.DateNow THEN COALESCE(TodayUp,0)+excluded.TodayUp ELSE excluded.TodayUp END,
                TodayDown=CASE WHEN DateNow>excluded.DateNow THEN TodayDown
                    WHEN DateNow=excluded.DateNow THEN COALESCE(TodayDown,0)+excluded.TodayDown ELSE excluded.TodayDown END,
                DateNow=MAX(COALESCE(DateNow,0),excluded.DateNow)
            RETURNING TotalUp, TotalDown
            """, [.integer(up), .integer(down), .integer(up), .integer(down), .integer(entry.day), .text(entry.node)]).first
    }

    func clearTraffic() throws {
        let db = try RuntimeDatabase(url: databaseURL, writable: true)
        try db.transaction { db in
            _ = try db.query("DELETE FROM ServerStatItem")
            if FileManager.default.fileExists(atPath: trafficJournal.path) {
                _ = try db.query("CREATE TABLE IF NOT EXISTS NativeTrafficReceipt (Slot INTEGER PRIMARY KEY, Batch TEXT)")
                let last = pendingTraffic.entries.isEmpty ? recoveredTraffic.last ?? pendingTraffic : pendingTraffic
                _ = try db.query("INSERT OR REPLACE INTO NativeTrafficReceipt VALUES (1, ?)", [.text(last.id.uuidString)])
            }
        }
        recoveredTraffic.removeAll()
        pendingTraffic = TrafficBatch()
        try? FileManager.default.removeItem(at: trafficJournal)
        catalogCache = CatalogCache()
    }
}
