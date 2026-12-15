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
        let rows = try db.query(sql, parameters).map { row in
            let value = Self.nodeDocument(from: row)
            let kind = value["configType"].text, port = Int(value["port"].text) ?? 0
            let configuredNetwork = value["network"].text
            let networks = ["raw", "kcp", "ws", "httpupgrade", "xhttp", "grpc"]
            let id = value["indexId"].text
            return Profile(indexId: id, remarks: value["remarks"].text, protocol: kind,
                           address: value["address"].text, port: port,
                           network: networks.contains(configuredNetwork) ? configuredNetwork : "raw",
                           streamSecurity: value["streamSecurity"].text, subscriptionId: value["subid"].text,
                           subscriptionName: value["groupName"] == .null ? nil : value["groupName"].text,
                           coreType: value["coreType"] == .null ? "xray" : value["coreType"].text,
                           delay: Int(value["delay"].text) ?? 0, isCurrent: id == settings["IndexId"].text,
                           totalUp: Double(value["totalUp"].text) ?? 0, totalDown: Double(value["totalDown"].text) ?? 0,
                           canTest: (NodeKind(canonicalName: kind)?.supportsDirectLatencyTest ?? true) && port > 0,
                           sort: Int(value["sort"].text) ?? 0, speed: Double(value["speed"].text) ?? 0,
                           ipInfo: value["ipInfo"] == .null ? nil : value["ipInfo"].text,
                           todayUp: Double(value["todayUp"].text) ?? 0, todayDown: Double(value["todayDown"].text) ?? 0,
                           city: value["city"] == .null ? nil : value["city"].text,
                           alpn: value["alpn"] == .null ? nil : value["alpn"].text)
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
            let value = Self.nodeDocument(from: row)
            return ProfileObservation(indexId: value["indexId"].text, delay: Int(value["delay"].text) ?? 0,
                                      totalUp: Double(value["totalUp"].text) ?? 0, totalDown: Double(value["totalDown"].text) ?? 0)
        }
        catalogCache.observations = rows
        catalogCache.observationIndex = Dictionary(rows.indices.map { (rows[$0].indexId, $0) }, uniquingKeysWith: { a, _ in a })
        return rows
    }
}
