import Foundation
import V2rayMKit

protocol RecentConnectionParsing: Sendable {
    func recent(_ entries: ArraySlice<LogEntry>, since start: Date) async -> [RecentConnection]
}

/// Parsing dense batches must yield the UI executor. Log polls are single-flight
/// and commit their cursor only after checking the session again.
actor RecentConnectionParser: RecentConnectionParsing {
    func recent(_ entries: ArraySlice<LogEntry>, since start: Date) -> [RecentConnection] {
        RecentConnection.recent(entries, previous: [], since: start)
    }
}

@MainActor final class DashboardMonitor: ObservableObject {
    struct Session: Equatable {
        let running: Bool
        let id: UUID?
        let profile: String?
        let startedAt: String?
        let cursor: Int64?
        init(_ state: RuntimeStatus?) {
            running = state?.coreRunning == true
            id = state?.coreSessionID
            profile = state?.runningProfileId
            startedAt = state?.coreStartedAt
            cursor = state?.logStartCursor
        }
        // Native logs use a monotonic sequence across stops and clears. Older
        // status fixtures without a cursor retain timestamp filtering.
        var start: Date { cursor == nil ? DashboardStatus.date(startedAt) ?? .distantPast : .distantPast }
        func currentEntries(_ entries: [LogEntry]) -> ArraySlice<LogEntry> {
            guard running else { return [] }
            guard let cursor else { return entries[...] }
            // Native history is sequence-ordered. Slice the batch without copying it
            // or scanning a large prefix of the previous session on the main actor.
            var low = entries.startIndex, high = entries.endIndex
            while low < high {
                let mid = low + (high - low) / 2
                if (entries[mid].sequence ?? 0) <= cursor { low = mid + 1 }
                else { high = mid }
            }
            return entries[low...]
        }
    }
    @Published private(set) var connections: [RecentConnection] = []
    private var session = Session(nil)

    func synchronize(with state: RuntimeStatus?) {
        let next = Session(state)
        guard session != next else { return }
        session = next
        if !connections.isEmpty { connections = [] }
    }

    func update(state: RuntimeStatus, recent: [RecentConnection]) {
        synchronize(with: state)
        guard session.running, !recent.isEmpty else { return }
        let merged = RecentConnection.merging(recent, previous: connections, since: session.start)
        if merged != connections { connections = merged }
    }
}
