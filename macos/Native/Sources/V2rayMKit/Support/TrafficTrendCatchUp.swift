import Foundation

/// A frozen viewport for returning to the dashboard. Its dates stay fixed while
/// the renderer blends directly to the latest viewport on its own time axis.
public struct TrafficTrendCatchUp: Equatable, Sendable {
    public static let duration: TimeInterval = 0.45
    public let startedAt: Date
    public let displayDate: Date
    public let samples: [TrafficTrendSample]
    public let ceiling: Double

    public init(previous: TrafficTrend, displayedAt: Date, resumedAt: Date) {
        startedAt = resumedAt
        displayDate = previous.displayDate(at: displayedAt)
        samples = previous.plotSamples(at: displayDate)
        ceiling = max(1, (samples.map(\.maximum).max() ?? 0) * 1.12)
    }

    public init(holding previous: Self, resumedAt: Date) {
        startedAt = resumedAt
        displayDate = previous.displayDate
        samples = previous.samples
        ceiling = previous.ceiling
    }

    public static func progress(after seconds: TimeInterval) -> Double {
        let value = min(1, max(0, seconds / duration))
        return value * value * (3 - 2 * value)
    }

    /// Bounded continuous glide duration for overlapping pause intervals (< 5 min).
    public static func bridgeDuration(for gap: TimeInterval) -> TimeInterval {
        let ratio = min(1, max(0, gap / TrafficTrend.duration))
        return 0.45 + ratio * 0.55
    }

    /// Retains frozen prefix points older than the pruned live window so the
    /// left edge glides out smoothly while background samples enter from the right.
    public static func mergedSamples(frozen: [TrafficTrendSample], live: [TrafficTrendSample]) -> [TrafficTrendSample] {
        guard let firstLive = live.first?.date else { return frozen }
        let prefix = frozen.filter { $0.date < firstLive }
        return prefix.isEmpty ? live : prefix + live
    }
}
