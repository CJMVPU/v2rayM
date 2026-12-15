import Foundation

package enum MaintenanceAction: Hashable, CaseIterable, Sendable {
    case subscriptions, saveState, cleanFiles, geo

    func interval(geoHours: Int) -> TimeInterval? {
        switch self {
        case .subscriptions: return 60
        case .saveState: return 1200
        case .cleanFiles: return 3600
        case .geo: return geoHours > 0 ? Double(geoHours) * 3600 : nil
        }
    }
}

/// Deadlines retain the original cadence. A wake or a slow operation coalesces
/// missed runs into a single catch-up, without moving the next regular deadline.
package struct MaintenanceSchedule: Sendable {
    package enum Outcome { case success, deferred, failed }
    package struct Job: Sendable {
        package var due: Date
        package var lastSuccess: Date?
        package var retry: Date?
        package var deferred = false
        var interval: TimeInterval
    }
    package private(set) var jobs = [MaintenanceAction: Job]()
    private let start: Date
    package init(start: Date) { self.start = start }

    package mutating func ready(at now: Date, geoHours: Int) -> [MaintenanceAction] {
        var result = [MaintenanceAction]()
        for action in MaintenanceAction.allCases {
            guard let period = action.interval(geoHours: geoHours) else { jobs[action] = nil; continue }
            if jobs[action]?.interval != period {
                let previous = jobs[action]?.lastSuccess
                jobs[action] = Job(due: (previous ?? start) + period, lastSuccess: previous, interval: period)
            }
            if let job = jobs[action], now >= job.due, now >= (job.retry ?? .distantPast) { result.append(action) }
        }
        return result
    }

    package mutating func finish(_ action: MaintenanceAction, _ outcome: Outcome, at now: Date) {
        guard var job = jobs[action] else { return }
        job.deferred = outcome == .deferred
        switch outcome {
        case .success:
            job.lastSuccess = now
            job.retry = nil
            let periods = max(1, floor(now.timeIntervalSince(job.due) / job.interval) + 1)
            job.due.addTimeInterval(periods * job.interval)
        case .deferred: job.retry = now + 5
        case .failed: job.retry = now + min(job.interval, 300)
        }
        jobs[action] = job
    }

    package func delay(at now: Date) -> TimeInterval {
        let next = jobs.values.map { max($0.due, $0.retry ?? .distantPast) }.min() ?? now + 60
        return min(60, max(1, next.timeIntervalSince(now)))
    }
}
