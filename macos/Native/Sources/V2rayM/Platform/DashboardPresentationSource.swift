import SwiftUI
import Combine
import V2rayMKit

/// One value snapshot isolates the retained surface from background telemetry.
/// The model keeps collecting data; only presentation is suspended.
struct DashboardSnapshot: Equatable, Sendable {
    var now: Date
    var state: DashboardStatus
    var status: RuntimeStatus?
    var trend: TrafficTrend
    var trendCatchUp: TrafficTrendCatchUp?
    var connections: [RecentConnection]
    let node: Profile?
    // A missing speed sample or an idle connection list must not mask the mode.
    var modeReady: Bool { state.active || state == .local }
    var rates: [Double]? {
        guard modeReady, status?.trafficEnabled == true else { return nil }
        return status?.traffic?.rates(at: now)
    }
    var nodeCity: String {
        let city = node?.city?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return city.isEmpty ? "未知" : city
    }
    var helperReady: Bool
    var connecting: Bool
    @MainActor init(model: AppModel, now: Date = Date()) {
        self.now = now; state = model.displayStatus(at: now); status = model.status
        let id = status?.coreRunning == true ? status?.runningProfileId : status?.currentProfileId
        node = model.profiles.first { $0.id == id }
        trend = model.trafficTrend
        connections = model.dashboard.connections
        helperReady = model.ready && model.tun?.helperAvailable == true
        connecting = model.connecting
    }
}

@MainActor final class DashboardPresentationSource: ObservableObject {
    @Published private(set) var snapshot: DashboardSnapshot
    let model: AppModel
    private var enabled = false
    private var subscriptions: [AnyCancellable] = []
    private var timer: Timer?
    private var timerRepeating = false
    private var scheduledStalenessRefresh: Date?
    private var queued = false
    private var frozenAt: Date?
    private var catchUp: TrafficTrendCatchUp?
    private var receivedSamplesSinceResume = false
    init(model: AppModel) { self.model = model; snapshot = DashboardSnapshot(model: model) }
    func setEnabled(_ enabled: Bool) {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        subscriptions.removeAll(); stopTimer()
        guard enabled else { frozenAt = Date(); return }
        let resumedAt = Date()
        if let frozenAt {
            let frozen = TrafficTrendCatchUp(previous: snapshot.trend, displayedAt: frozenAt, resumedAt: resumedAt)
            // A second suspension may arrive before the first fresh sample.
            if !frozen.samples.isEmpty || receivedSamplesSinceResume || catchUp == nil {
                catchUp = frozen
            } else if let held = catchUp {
                catchUp = TrafficTrendCatchUp(holding: held, resumedAt: resumedAt)
            }
        }
        frozenAt = nil
        receivedSamplesSinceResume = false
        refresh()
        for publisher in [model.objectWillChange, model.telemetry.objectWillChange,
                          model.dashboard.objectWillChange, model.profileState.objectWillChange] {
            subscriptions.append(publisher.sink { [weak self] in self?.scheduleRefresh() })
        }
    }
    private func stopTimer() {
        timer?.invalidate(); timer = nil
        timerRepeating = false
        scheduledStalenessRefresh = nil
    }
    private func scheduleTimer(for latest: DashboardSnapshot) {
        guard enabled else { stopTimer(); return }
        if latest.status?.coreRunning == true {
            guard !timerRepeating else { return }
            stopTimer()
            timerRepeating = true
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            self.timer = timer; RunLoop.main.add(timer, forMode: .common)
            return
        }
        // When idle, only wake once if a fresh status could turn stale after 8 seconds.
        guard model.ready, let lastRefresh = model.lastStatusRefresh, latest.state != .stale, latest.state != .offline else {
            stopTimer()
            return
        }
        if !timerRepeating && scheduledStalenessRefresh == lastRefresh && timer != nil { return }
        stopTimer()
        let remaining = 8.05 - latest.now.timeIntervalSince(lastRefresh)
        guard remaining > 0 else { return }
        scheduledStalenessRefresh = lastRefresh
        let timer = Timer(timeInterval: remaining, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stopTimer()
                self?.refresh()
            }
        }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
    }
    private func scheduleRefresh() {
        guard enabled, !queued else { return }
        queued = true
        // ObservableObject emits before mutation; combine a burst into one read.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.queued = false; self.refresh()
        }
    }
    private func refresh() {
        guard enabled else { return }
        var latest = DashboardSnapshot(model: model)
        if !receivedSamplesSinceResume, !latest.trend.plotSamples(at: latest.now).isEmpty {
            receivedSamplesSinceResume = true
        }
        latest.trendCatchUp = catchUp
        snapshot = latest
        scheduleTimer(for: latest)
    }
    isolated deinit { timer?.invalidate() }
}
