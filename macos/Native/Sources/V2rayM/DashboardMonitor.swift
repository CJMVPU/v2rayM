import Foundation
import V2rayMKit

protocol RecentConnectionParsing: Sendable {
    func recent(_ entries: [LogEntry], since start: Date) async -> [RecentConnection]
}

/// Parsing dense batches must yield the UI executor. Log polls are single-flight
/// and commit their cursor only after checking the session again.
actor RecentConnectionParser: RecentConnectionParsing {
    func recent(_ entries: [LogEntry], since start: Date) -> [RecentConnection] {
        RecentConnection.recent(entries, previous: [], since: start)
    }
}

@MainActor final class DashboardMonitor: ObservableObject {
    struct Session: Equatable {
        let id: UUID?
        let profile: String?
        let startedAt: String?
        let cursor: Int64?
        init(_ state: RuntimeStatus?) {
            id = state?.coreSessionID
            profile = state?.runningProfileId
            startedAt = state?.coreStartedAt
            cursor = state?.logStartCursor
        }
        // Native logs use a monotonic sequence across stops and clears. Older
        // status fixtures without a cursor retain timestamp filtering.
        var start: Date { cursor == nil ? DashboardStatus.date(startedAt) ?? .distantPast : .distantPast }
        func currentEntries(_ entries: [LogEntry]) -> [LogEntry] {
            guard let cursor else { return entries }
            return Array(entries.drop { ($0.sequence ?? 0) <= cursor })
        }
    }
    @Published private(set) var connections: [RecentConnection] = []
    private var session = Session(nil)

    func update(state: RuntimeStatus, recent: [RecentConnection]) {
        let nextSession = Session(state)
        if session != nextSession {
            session = nextSession; connections = []
        }
        guard state.coreRunning else { if !connections.isEmpty { connections = [] }; return }
        if !recent.isEmpty {
            let merged = RecentConnection.merging(recent, previous: connections, since: nextSession.start)
            if merged != connections { connections = merged }
        }
    }
}
