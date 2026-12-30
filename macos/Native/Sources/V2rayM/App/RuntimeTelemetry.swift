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
@MainActor final class ProfileListObservation: ObservableObject {
    @Published var profiles: [Profile] = []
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
enum LogFilterLevel: String, CaseIterable, Hashable {
    case all = "全部"
    case error = "错误"
    case warning = "警告"
    case info = "信息"
    case debug = "调试"
    func matches(_ entry: LogEntry) -> Bool {
        switch self {
        case .all: return true
        case .error: return LogKind.classify(entry) == .error
        case .warning: return LogKind.classify(entry) == .warning
        case .info:
            let kind = LogKind.classify(entry)
            return kind == .info || kind == .lifecycle
        case .debug: return LogKind.classify(entry) == .debug
        }
    }
}

struct ObservedLogConsole: View {
    @ObservedObject var state: LogObservation
    var level: LogFilterLevel = .all
    var query: String = ""
    var body: some View {
        let (allEntries, position) = state.snapshot()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtering = level != .all || !trimmed.isEmpty
        let displayed = filtering ? allEntries.filter { entry in
            level.matches(entry) && (trimmed.isEmpty || entry.message.localizedCaseInsensitiveContains(trimmed) || entry.source.localizedCaseInsensitiveContains(trimmed))
        } : allEntries
        LogConsole(entries: displayed, totalCount: allEntries.count, position: filtering ? nil : position, document: state.document)
            .overlay {
                if displayed.isEmpty {
                    Text(allEntries.isEmpty ? "暂无日志" : "没有匹配的日志")
                        .font(AppFont.body).foregroundStyle(DashboardTheme.muted)
                        .allowsHitTesting(false)
                }
            }
    }
}
