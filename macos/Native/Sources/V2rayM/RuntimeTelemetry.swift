import SwiftUI
import V2rayMKit

/// High-frequency observations publish only to their own visible consumers.
@MainActor final class RuntimeTelemetry: ObservableObject {
    @Published var status: RuntimeStatus?
    @Published private(set) var trend = TrafficTrend()
    func record(_ state: RuntimeStatus, now: Date) {
        var next = trend
        next.record(state, now: now)
        if next != trend { trend = next }
    }
}
@MainActor final class NoticeObservation: ObservableObject {
    @Published var message: String?
    @Published var error: String?
}

@MainActor final class LogObservation: ObservableObject {
    @Published var entries: [LogEntry] = [] { didSet { position = nil } }
    private weak var source: NativeRuntimeHost?
    private var epoch = UUID()

    func invalidate(from host: NativeRuntimeHost) {
        source = host
        objectWillChange.send()
    }

    func snapshot() -> ([LogEntry], NativeLogDocument.HistoryPosition?) {
        guard let source else { return (entries, position) }
        let value = source.logSnapshot()
        return (value.entries, .init(epoch: epoch, headOffset: value.head))
    }
    private(set) var position: NativeLogDocument.HistoryPosition?

    func restartHistory() { source = nil; epoch = UUID(); entries = []; position = nil }
    func publish(_ history: RollingLogBuffer) {
        source = nil
        entries = history.entries
        position = .init(epoch: epoch, headOffset: history.headOffset)
    }
    // One reader per app window retains selection and the reading position across navigation.
    // Opening another page stops rendering; the next visit applies the accumulated delta.
    private(set) lazy var document = NativeLogDocument()
}
struct ObservedLogConsole: View {
    @ObservedObject var state: LogObservation
    var body: some View {
        let (entries, position) = state.snapshot()
        LogConsole(entries: entries, position: position, document: state.document)
            .overlay {
                if entries.isEmpty {
                    Text("暂无日志").font(AppFont.body).foregroundStyle(DashboardTheme.muted)
                        .allowsHitTesting(false)
                }
            }
    }
}
