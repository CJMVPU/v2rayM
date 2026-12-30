import Foundation

extension NativeConfigurationStore {
    public func profileCatalog(group: String? = "", includeStatistics: Bool = false, search: String? = nil) throws -> [Profile] {
        let cacheable = group == "" && !includeStatistics && search == nil
        if cacheable {
            catalogCache.validate(catalogStamp())
            if let rows = catalogCache.metadata { return rows }
        }
        let db = try RuntimeDatabase(url: databaseURL)
        let settings = try statusSettings()
        let group = group ?? settings["SubIndexId"].text
        let statistics = includeStatistics && settings["GuiItem"]["EnableStatistics"].flag
        let totals = statistics ? "st.TotalUp, st.TotalDown, st.TodayUp, st.TodayDown" : "0 AS TotalUp, 0 AS TotalDown, 0 AS TodayUp, 0 AS TodayDown"
        let join = statistics ? "LEFT JOIN " + Self.datedTrafficRelation + " st ON st.IndexId = p.IndexId" : ""
        let filter = group.isEmpty ? "" : "WHERE p.Subid = ?"
        let sql = """
            SELECT p.IndexId, p.ConfigType, p.CoreType, p.Remarks, p.City, p.Alpn, p.Address, p.Port, p.Network,
                   p.StreamSecurity, p.Subid, s.Remarks AS GroupName, x.Delay, x.Sort, x.Speed, x.IpInfo, \(totals)
            FROM ProfileItem p LEFT JOIN SubItem s ON s.Id = p.Subid
            LEFT JOIN ProfileExItem x ON x.IndexId = p.IndexId \(join) \(filter)
            ORDER BY COALESCE(x.Sort, 0), p.rowid
            """
        var parameters: [RuntimeDatabase.Value] = statistics ? try Self.datedTrafficParameters(at: Date()) : []
        if !group.isEmpty { parameters.append(.text(group)) }
        let networks: Set<String> = ["raw", "kcp", "ws", "httpupgrade", "xhttp", "grpc"]
        let currentID = settings["IndexId"].text
        let rows = try db.query(sql, parameters).map { row -> Profile in
            let kind: String
            if case .integer(let code) = row["ConfigType"], let name = NodeKind(rawValue: code)?.canonicalName { kind = name }
            else { kind = row.string("ConfigType") }
            let coreType: String
            switch row["CoreType"] {
            case .none, .null: coreType = "xray"
            case .integer(2): coreType = "xray"
            default: coreType = row.string("CoreType")
            }
            let port = row.int("Port")
            let configuredNetwork = row.string("Network")
            let id = row.string("IndexId")
            return Profile(indexId: id, remarks: row.string("Remarks"), protocol: kind,
                           address: row.string("Address"), port: port,
                           network: networks.contains(configuredNetwork) ? configuredNetwork : "raw",
                           streamSecurity: row.string("StreamSecurity"), subscriptionId: row.string("Subid"),
                           subscriptionName: row.optionalString("GroupName"),
                           coreType: coreType,
                           delay: row.int("Delay"), isCurrent: id == currentID,
                           totalUp: row.double("TotalUp"), totalDown: row.double("TotalDown"),
                           canTest: (NodeKind(canonicalName: kind)?.supportsDirectLatencyTest ?? true) && port > 0,
                           sort: row.int("Sort"), speed: row.double("Speed"),
                           ipInfo: row.optionalString("IpInfo"),
                           todayUp: row.double("TodayUp"), todayDown: row.double("TodayDown"),
                           city: row.optionalString("City"),
                           alpn: row.optionalString("Alpn"))
        }
        if cacheable { catalogCache.metadata = rows }
        return RuntimeSearch.filter(rows, pattern: search?.trimmingCharacters(in: .whitespacesAndNewlines),
                                    budget: .seconds(2)) { [$0.remarks, $0.address] }
    }
}

extension NativeConfigurationStore {
    func routeDocuments() throws -> [SettingsValue] {
        let db = try RuntimeDatabase(url: databaseURL)
        return try db.query("SELECT * FROM RoutingItem ORDER BY Sort").map { row in
            var document = Self.nodeDocument(from: row)
            for column in ["Enabled", "Locked", "IsActive"] {
                document[column.prefix(1).lowercased() + column.dropFirst()] = .bool(row[column] == .integer(1))
            }
            return document
        }
    }

    func profileObservations(at now: Date = Date()) throws -> [ProfileObservation] {
        let month = try Self.statisticsMonthBounds(now)
        catalogCache.validate(catalogStamp(), monthStart: month.start)
        if let rows = catalogCache.observations { return rows }
        let enabled = try statusSettings()["GuiItem"]["EnableStatistics"].flag
        let db = try RuntimeDatabase(url: databaseURL)
        let query = enabled ? """
            WITH ids AS (SELECT IndexId FROM ProfileExItem UNION SELECT IndexId FROM ServerStatItem)
            SELECT ids.IndexId, x.Delay,
                   CASE WHEN s.DateNow>=?1 AND s.DateNow<?2 THEN s.TotalUp ELSE 0 END AS TotalUp,
                   CASE WHEN s.DateNow>=?1 AND s.DateNow<?2 THEN s.TotalDown ELSE 0 END AS TotalDown
            FROM ids
            LEFT JOIN ProfileExItem x ON x.IndexId=ids.IndexId LEFT JOIN ServerStatItem s ON s.IndexId=ids.IndexId
            """ : "SELECT IndexId, Delay, 0 AS TotalUp, 0 AS TotalDown FROM ProfileExItem"
        let parameters: [RuntimeDatabase.Value] = enabled ? [.integer(month.start), .integer(month.end)] : []
        let rows = try db.query(query, parameters).map { row in
            ProfileObservation(indexId: row.string("IndexId"), delay: row.int("Delay"),
                               totalUp: row.double("TotalUp"), totalDown: row.double("TotalDown"))
        }
        catalogCache.observations = rows
        catalogCache.observationIndex = Dictionary(rows.indices.map { (rows[$0].indexId, $0) }, uniquingKeysWith: { a, _ in a })
        return rows
    }
}
