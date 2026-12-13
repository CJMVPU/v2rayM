import Foundation

actor NativeTrafficSampler {
    let store: NativeConfigurationStore
    let nodeID: String
    private let readTimeout: Duration
    private let counters: @Sendable () async -> [Int64]?
    private var task: Task<Void, Never>?
    private var enabled: Bool
    private let onFailure: @Sendable () -> Void
    private var warned = false
    private var last = [Int64](repeating: 0, count: 4)
    private var lastRead = Date()
    private struct Sample { let at: Date; let seconds: Double; let amounts: [Int64] }
    private var window = [Sample]()
    private let timestamps: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    init(store: NativeConfigurationStore, nodeID: String, statistics: Bool,
         readTimeout: Duration = .seconds(1), onFailure: @escaping @Sendable () -> Void = {},
         counters: @escaping @Sendable () async -> [Int64]?) {
        self.onFailure = onFailure
        self.store = store
        self.nodeID = nodeID
        self.readTimeout = readTimeout
        self.counters = counters
        enabled = statistics
    }

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                await self?.sample()
            }
        }
    }

    private func pause() async {
        task?.cancel()
        await task?.value
        task = nil
    }

    func stop(flush: Bool) async {
        await pause()
        guard flush else { return }
        // Caller cancellation must not cancel the last accounting interval.
        // Join before the runtime releases this session's counters.
        await Task {
            if !(await sample()), !(await sample()), enabled { warn() }
            if !(await store.flushTraffic()) { warn() }
        }.value
    }

    func setStatistics(_ value: Bool) async {
        guard enabled != value else { return }
        await pause()
        // Close the previous accounting interval before changing whether its bytes are persisted.
        var sampled = await sample()
        if !sampled { sampled = await sample() }
        if !sampled { discardBaseline = true; warn() }
        enabled = value
        start()
    }

    private var discardBaseline = false

    private func warn() {
        if !warned { warned = true; onFailure() }
    }

    // Only the winning read can reach the store. Even a non-cooperative
    // counter provider returning after the deadline cannot commit a late sample.
    private func readCounters() async -> [Int64]? {
        let (values, result) = AsyncStream<[Int64]>.makeStream()
        let read = Task { [counters] in
            if let value = await counters() { result.yield(value) }
            result.finish()
        }
        let deadline = Task { [readTimeout] in
            try await Task.sleep(for: readTimeout)
            result.finish()
        }
        defer { read.cancel(); deadline.cancel() }
        var iterator = values.makeAsyncIterator()
        return await iterator.next()
    }

    @discardableResult private func sample() async -> Bool {
        do {
            guard let current = await readCounters(), current.count == last.count, !Task.isCancelled else { return false }
            let now = Date(), seconds = now.timeIntervalSince(lastRead)
            let delta = zip(current, last).map(-)
            if delta.contains(where: { $0 < 0 }) || discardBaseline {
                discardBaseline = false
                window.removeAll()
            } else {
                // Ownership of this interval transfers to the store even if
                // SQLite is busy. Never count it again on the next observation.
                if enabled && (delta[0] != 0 || delta[1] != 0) {
                    let committed = try await store.enqueueTraffic(nodeID: nodeID, up: delta[0], down: delta[1], date: now)
                    if committed { warned = false } else { warn() }
                } else if await store.flushTraffic() { warned = false }
                window.removeAll { now.timeIntervalSince($0.at) >= 60 }
                if seconds > 0 && seconds <= 15 {
                    window.append(Sample(at: now, seconds: seconds, amounts: delta))
                } else { window.removeAll() }
            }
            lastRead = now
            last = current
            return true
        } catch { return false }
    }

    func snapshot(at now: Date) -> RuntimeTraffic? {
        guard let end = window.last?.at, (-2..<12).contains(now.timeIntervalSince(end)) else { return nil }
        let start = end.addingTimeInterval(-60)
        var totals = [Double](repeating: 0, count: 4)
        var duration = 0.0
        for sample in window {
            let overlap = min(sample.seconds, sample.at.timeIntervalSince(start))
            guard overlap > 0 else { continue }
            duration += overlap
            for index in totals.indices { totals[index] += Double(sample.amounts[index]) * overlap / sample.seconds }
        }
        guard duration > 0 else { return nil }
        return RuntimeTraffic(proxyUp: totals[0], proxyDown: totals[1], directUp: totals[2], directDown: totals[3],
                              sampleSeconds: duration, sampledAt: timestamps.string(from: end))
    }
}

extension NativeConfigurationStore {
    /// A node can stay idle for days. Scope its daily counters at read time without resetting its totals.
    static let datedTrafficRelation = """
        (SELECT IndexId, TotalUp, TotalDown,
                CASE WHEN DateNow=?1 THEN TodayUp ELSE 0 END AS TodayUp,
                CASE WHEN DateNow=?1 THEN TodayDown ELSE 0 END AS TodayDown
         FROM ServerStatItem)
        """

    static func statisticsDayTicks(_ date: Date) throws -> Int64 {
        // DateTime.Now.Date.Ticks in legacy ServerStatItem is a local Gregorian calendar date.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let localDay = calendar.dateComponents([.year, .month, .day], from: date)
        calendar.timeZone = .gmt
        guard let midnight = calendar.date(from: localDay) else { throw ClientFailure("statistics_date_invalid") }
        return Int64(midnight.timeIntervalSince1970) * 10_000_000 + 621355968000000000
    }
}
