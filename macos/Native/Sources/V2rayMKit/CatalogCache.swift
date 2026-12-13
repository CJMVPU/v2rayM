import Foundation

/// Cache only the unfiltered, non-statistical catalog used by the UI. Replacement
/// of either file or an external WAL commit also invalidates all derived views.
struct CatalogCache {
    struct Stamp: Equatable {
        let database: FileRevision
        let wal: FileRevision?
        let settings: FileRevision
    }

    var stamp: Stamp?
    var metadata: [Profile]?
    var observations: [ProfileObservation]?
    var routes: [RoutingProfile]?
    var observationIndex = [String: Int]()
    var expires = ContinuousClock.now

    mutating func validate(_ current: Stamp?) {
        guard current == nil || stamp != current || ContinuousClock.now >= expires else { return }
        self = CatalogCache()
        stamp = current
        expires = .now + .seconds(90)
    }

    mutating func record(id: String, up: Int64, down: Int64) {
        guard let i = observationIndex[id] else {
            observations = nil
            observationIndex.removeAll()
            return
        }
        observations?[i].totalUp = Double(up)
        observations?[i].totalDown = Double(down)
    }
}

extension NativeConfigurationStore {
    func catalogStamp() -> CatalogCache.Stamp? {
        guard let db = FileRevision(databaseURL), let settings = FileRevision(settingsURL) else { return nil }
        return .init(database: db, wal: FileRevision(URL(fileURLWithPath: databaseURL.path + "-wal")), settings: settings)
    }

    func cachedRoutes() throws -> [RoutingProfile] {
        catalogCache.validate(catalogStamp())
        if let rows = catalogCache.routes { return rows }
        let rows = try routingProfiles()
        catalogCache.routes = rows
        return rows
    }
}
