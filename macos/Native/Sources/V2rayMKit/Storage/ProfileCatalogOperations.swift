import Foundation

extension NativeConfigurationStore {
    func copyProfiles(_ ids: [String]) throws {
        let db = try RuntimeDatabase(url: databaseURL, writable: true)
        let wanted = Array(Set(ids.filter { !$0.isEmpty }))
        guard !wanted.isEmpty else { throw ClientFailure("profile_not_found") }
        try db.transaction { db in
            var indexed = [(rowid: Int64, row: RuntimeDatabase.Row)]()
            for start in stride(from: 0, to: wanted.count, by: 500) {
                let chunk = Array(wanted[start..<min(start + 500, wanted.count)])
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                let batch = try db.query("SELECT rowid AS _rowid, * FROM ProfileItem WHERE IndexId IN (\(placeholders))", chunk.map(RuntimeDatabase.Value.text))
                for var row in batch {
                    let rowid: Int64
                    if case .integer(let n) = row.removeValue(forKey: "_rowid") { rowid = n } else { rowid = 0 }
                    indexed.append((rowid, row))
                }
            }
            let rows = indexed.sorted { $0.rowid < $1.rowid }.map(\.row)
            guard !rows.isEmpty else { throw ClientFailure("profile_not_found") }
            for var row in rows {
                if [.integer(2), .integer(13)].contains(row["ConfigType"]) { throw ClientFailure("custom_profile_copy_unavailable") }
                let originalID = row["IndexId"]!
                let newID = RuntimeDatabase.Value.text(UUID().uuidString)
                row["IndexId"] = newID
                row["IsSub"] = .integer(0)
                let name = Self.nodeDocument(from: row)["remarks"].text
                row["Remarks"] = .text(name + "-clone")
                try Self.insertProfile(row, into: db)
                if var group = try db.query("SELECT * FROM ProfileGroupItem WHERE IndexId=?", [originalID]).first {
                    group["IndexId"] = newID
                    try Self.insertProfile(group, into: db, group: true)
                }
            }
        }
    }

    func moveProfiles(_ ids: [String], group: String) throws {
        let db = try RuntimeDatabase(url: databaseURL, writable: true)
        try db.transaction { db in
            try Self.checkGroup(group, db)
            var found = false
            let stmt = try db.prepare("""
                UPDATE ProfileItem SET IsSub=CASE WHEN COALESCE(Subid,'')=? THEN IsSub ELSE 0 END, Subid=?
                WHERE IndexId=? RETURNING IndexId
                """)
            for id in Set(ids) {
                let updated = try stmt.execute([.text(group), .text(group), .text(id)])
                if !updated.isEmpty { found = true }
            }
            guard found else { throw ClientFailure("profile_not_found") }
        }
    }

    private static func checkGroup(_ group: String, _ db: RuntimeDatabase) throws {
        if !group.isEmpty, try db.query("SELECT Id FROM SubItem WHERE Id=?", [.text(group)]).isEmpty { throw ClientFailure("subscription_not_found") }
    }

    func selectGroup(_ id: String) throws {
        try Self.checkGroup(id, RuntimeDatabase(url: databaseURL))
        var settings = try readSettings()
        settings["SubIndexId"] = .string(id)
        try writeSettings(settings)
    }

    func sortProfiles(group: String?, column: String, ascending: Bool) throws {
        let settings = try readSettings()
        let id = group ?? settings["SubIndexId"].text
        let numeric = ["configtype":"p.ConfigType", "port":"p.Port", "delayval":"x.Delay", "speedval":"x.Speed",
                       "todaydown":"s.TodayDown", "todayup":"s.TodayUp", "totaldown":"s.TotalDown", "totalup":"s.TotalUp", "def":"x.Sort"]
        let text = ["remarks":"p.Remarks", "address":"p.Address", "network":"p.Network", "streamsecurity":"p.StreamSecurity", "subremarks":"sub.Remarks", "ipinfo":"x.IpInfo"]
        let key = column.lowercased()
        let enabled = settings["GuiItem"]["EnableStatistics"].flag
        let needsTraffic = enabled && numeric[key]?.hasPrefix("s.") == true
        let needsSubscription = key == "subremarks"
        let order: String
        if let numeric = numeric[key] {
            order = numeric.hasPrefix("s.") && !enabled ? "COALESCE(NULL,0)" : "COALESCE(" + numeric + ",0)"
        } else if let field = text[key] { order = "COALESCE(" + field + ",'') COLLATE NOCASE" }
        else { throw ClientFailure("profile_sort_invalid") }
        let db = try RuntimeDatabase(url: databaseURL, writable: true)
        try db.transaction { db in
            let filter = id.isEmpty ? "" : "WHERE p.Subid=? "
            let invalidLast = ["delayval","speedval"].contains(key) ? "(" + order + " <= 0), " : ""
            let trafficJoin = needsTraffic ? "LEFT JOIN " + Self.datedTrafficRelation + " s ON s.IndexId=p.IndexId " : ""
            let subJoin = needsSubscription ? "LEFT JOIN SubItem sub ON sub.Id=p.Subid " : ""
            let sql = "SELECT p.IndexId FROM ProfileItem p LEFT JOIN ProfileExItem x ON p.IndexId=x.IndexId "
                + trafficJoin + subJoin + filter + "ORDER BY " + invalidLast + order + (ascending ? " ASC" : " DESC") + ", p.rowid"
            var parameters: [RuntimeDatabase.Value] = needsTraffic ? try Self.datedTrafficParameters(at: Date()) : []
            if !id.isEmpty { parameters.append(.text(id)) }
            let rows = try db.query(sql, parameters)
            guard !rows.isEmpty else { throw ClientFailure("profile_sort_failed") }
            try Self.applyOrder(rows.compactMap { $0["IndexId"] }, db)
        }
    }

    func moveProfile(id: String, direction: String, position: Int) throws {
        let group = try readSettings()["SubIndexId"].text
        let db = try RuntimeDatabase(url: databaseURL, writable: true)
        try db.transaction { db in
            let sql = "SELECT p.IndexId FROM ProfileItem p LEFT JOIN ProfileExItem x ON x.IndexId=p.IndexId "
                + (group.isEmpty ? "" : "WHERE p.Subid=? ") + "ORDER BY COALESCE(x.Sort,0),p.rowid"
            var ids = try db.query(sql, group.isEmpty ? [] : [.text(group)]).compactMap { $0["IndexId"] }
            guard let from = ids.firstIndex(of: .text(id)) else { throw ClientFailure("profile_not_found") }
            let to: Int
            switch direction.lowercased() {
            case "top": to = 0
            case "bottom": to = ids.count - 1
            case "up": to = max(0, from - 1)
            case "down": to = min(ids.count - 1, from + 1)
            case "position": to = max(0, min(ids.count - 1, position > from ? position - 1 : position))
            default: throw ClientFailure("profile_move_invalid")
            }
            ids.insert(ids.remove(at: from), at: to)
            try Self.applyOrder(ids, db)
        }
    }

    private static func applyOrder(_ keys: [RuntimeDatabase.Value], _ db: RuntimeDatabase) throws {
        let stmt = try db.prepare("INSERT INTO ProfileExItem (IndexId,Sort) VALUES (?,?) ON CONFLICT(IndexId) DO UPDATE SET Sort=excluded.Sort")
        for (index, key) in keys.enumerated() {
            _ = try stmt.execute([key, .integer(Int64(index + 1) * 10)])
        }
    }
}
