import SwiftUI
import V2rayMKit

struct HomeDashboard: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.windowVisibility) private var windowVisibility
    var body: some View { DashboardSession(model: model, sharedVisibility: windowVisibility) }
}

private struct DashboardSession: View {
    @Environment(\.dashboardVisibilityOverride) private var visibilityOverride
    @Environment(\.accessibilityReduceMotion) private var reduced
    @StateObject private var fallbackVisibility = DashboardVisibilityCoordinator()
    @StateObject private var source: DashboardPresentationSource
    private let sharedVisibility: DashboardVisibilityCoordinator?
    init(model: AppModel, sharedVisibility: DashboardVisibilityCoordinator?) {
        self.sharedVisibility = sharedVisibility
        _source = StateObject(wrappedValue: DashboardPresentationSource(model: model))
    }
    var body: some View {
        DashboardSessionBody(visibility: sharedVisibility ?? fallbackVisibility,
                             ownsVisibility: sharedVisibility == nil,
                             visibilityOverride: visibilityOverride,
                             reduced: reduced,
                             source: source)
    }
}

private struct DashboardSessionBody: View {
    @ObservedObject var visibility: DashboardVisibilityCoordinator
    let ownsVisibility: Bool
    let visibilityOverride: Bool?
    let reduced: Bool
    @ObservedObject var source: DashboardPresentationSource
    private var phase: DashboardPresentationPhase {
        visibilityOverride.map { $0 ? .live : .suspended } ?? visibility.phase
    }
    var body: some View {
        DashboardContent(data: source.snapshot, model: source.model).equatable()
            .environment(\.colorScheme, .dark)
            .environment(\.dashboardMotionEnabled, phase.rendersMotion)
            .environment(\.dashboardFlipsEnabled, phase.permitsFlips)
            .transaction {
                if !phase.rendersMotion { $0.disablesAnimations = true; $0.animation = nil }
            }
            .background {
                if visibilityOverride == nil && ownsVisibility {
                    DashboardVisibilityObserver(rendering: phase.rendersMotion) { state in
                        if !state.permitsRendering { source.setEnabled(false) }
                        visibility.update(state)
                    }
                }
            }
            .onAppear {
                bindPhaseObserver()
                source.setEnabled(phase.acceptsData)
            }
            .onChange(of: reduced) { _, _ in bindPhaseObserver() }
            .onChange(of: visibilityOverride) { _, _ in bindPhaseObserver() }
            .onChange(of: phase, initial: true) { _, phase in
                withAnimation(phase == .catchingUp && !reduced ? .easeInOut(duration: visibility.catchUpDuration) : nil) {
                    source.setEnabled(phase.acceptsData)
                }
            }
            .onDisappear {
                visibility.phaseChanged = nil
                source.setEnabled(false)
                if ownsVisibility { visibility.stop() }
            }
    }
    private func bindPhaseObserver() {
        let duration = visibility.catchUpDuration
        let reduceMotion = reduced, overridden = visibilityOverride != nil
        visibility.phaseChanged = { [weak source = self.source] phase in
            guard !overridden else { return }
            // Prepare the latest snapshot/replay after the window stage resumes.
            withAnimation(phase == .catchingUp && !reduceMotion ? .easeInOut(duration: duration) : nil) {
                source?.setEnabled(phase.acceptsData)
            }
        }
    }
}

private struct DashboardContent: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.data == rhs.data && lhs.model === rhs.model }
    let data: DashboardSnapshot
    let model: AppModel
    private var node: Profile? { data.node }
    private var nodeName: String {
        let name = node?.remarks ?? data.status?.runningProfileName ?? data.status?.currentProfileName ?? "尚未选择"
        return name.isEmpty ? "未命名节点" : name
    }
    private var protocols: String {
        guard let node else { return "等待选择节点" }
        var values = [node.protocol.uppercased(), node.network.isEmpty ? "TCP" : node.network.uppercased()]
        if let tls = node.streamSecurity, !tls.isEmpty { values.append(tls.uppercased()) }
        let labels = (node.alpn ?? "").split(whereSeparator: { $0 == "," || $0 == " " }).map { value in
            value == "h2" ? "HTTP/2" : value == "h3" ? "HTTP/3" : String(value).uppercased()
        }
        values.append(contentsOf: labels)
        return values.joined(separator: " / ")
    }
    var body: some View {
        Group {
            let state = data.state
            let rates = data.rates
            VStack(spacing: 0) {
                GeometryReader { geometry in
                    // Reserve the same card slots through idle, loading and live telemetry.
                    let cardSpace = max(0, geometry.size.height - 24 - 2 * 12)
                    HStack(spacing: 0) {
                        ConnectionDashboard(state: state, city: data.nodeCity,
                            nodeName: nodeName, startedAt: data.status?.coreStartedAt,
                            coreRunning: data.status?.coreRunning == true, rates: rates,
                            trend: data.trend, catchUp: data.trendCatchUp, trafficEnabled: data.status?.trafficEnabled,
                            now: data.now, connecting: data.connecting,
                            reconnect: { Task { await model.connect() } })
                            .frame(maxWidth: .infinity, maxHeight: .infinity).padding(12)
                        VStack(spacing: 12) {
                            DashboardDataCard(value: state, idle: DashboardStatus.stopped,
                                active: data.status?.coreRunning == true, ready: data.modeReady, slot: 0) { displayed, _ in
                                nodeCard(state: displayed).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            }.frame(height: cardSpace * 0.344)
                            DashboardDataCard(value: rates, idle: Optional<[Double]>.none,
                                active: data.status?.coreRunning == true, ready: rates != nil || data.status?.trafficEnabled == false, slot: 1) { displayed, _ in
                                trafficCard(rates: displayed, state: state).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            }.frame(height: cardSpace * 0.304)
                            RecentConnectionsCard(connections: data.connections,
                                coreRunning: data.status?.coreRunning == true)
                                .frame(height: cardSpace * 0.352)
                        }.frame(width: geometry.size.width * 0.325, height: max(0, geometry.size.height - 24))
                            .padding(.trailing, 12).padding(.vertical, 12)
                    }
                }

            }
        }
    }
    private func nodeCard(state: DashboardStatus) -> some View {
        let latency = node.map(\.delay).flatMap { $0 > 0 ? "\($0) ms" : nil }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                statusIcon(.shieldActive, title: "后台服务", enabled: data.helperReady)
                Rectangle().fill(DashboardTheme.line.opacity(0.5)).frame(width: 0.5, height: 32)
                statusIcon(.transfer, title: "系统代理", enabled: state == .system)
                Rectangle().fill(DashboardTheme.line.opacity(0.5)).frame(width: 0.5, height: 32)
                statusIcon(.link, title: "TUN", enabled: state == .tun)
            }.padding(.top, 2).padding(.bottom, 10)
            rule
            HStack(spacing: 0) {
                Text("当前节点 · ")
                    .foregroundStyle(DashboardTheme.muted)
                Text(latency ?? "—")
                    .monospacedDigit()
                    .foregroundStyle(node.map { RealityProfileRow.delayColor($0.delay) } ?? DashboardTheme.muted)
            }
            .font(AppFont.caption).padding(.top, 11)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("当前节点，延迟" + (latency ?? "未知"))
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(data.nodeCity).font(AppFont.size(21)).lineLimit(1).minimumScaleFactor(0.75)
                Text("·")
                Text(nodeName).font(AppFont.size(14))
                    .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading).help(nodeName)
            }.foregroundStyle(DashboardTheme.text)
                .padding(.top, 6).padding(.bottom, 8)
            Text(protocols).font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                .lineLimit(1).help("节点配置：" + protocols + "。ALPN 是配置值，不代表已协商的协议。")
            Text("Xray " + (data.status?.installedXrayVersion ?? "版本待读取"))
                .font(AppFont.caption)
                .foregroundStyle(DashboardTheme.muted.opacity(0.75)).lineLimit(1).padding(.top, 7)
        }.padding(12).dashboardPanel()
    }
    private func statusIcon(_ icon: ControlAsset, title: String, enabled: Bool) -> some View {
        VStack(spacing: 6) {
            RealityGlyph(asset: icon, size: 21, color: enabled ? DashboardTheme.directUpload : DashboardTheme.muted).frame(height: 28)
            Text(title).font(AppFont.caption).frame(height: 16)
        }.foregroundStyle(enabled ? DashboardTheme.directUpload : DashboardTheme.muted)
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .ignore).accessibilityLabel(title + (enabled ? "已就绪" : "未开启"))
    }
    private var rule: some View { Rectangle().fill(DashboardTheme.line.opacity(0.7)).frame(height: 0.5) }
    private func trafficCard(rates: [Double]?, state: DashboardStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("实时流量").font(AppFont.size(13))
            HStack(spacing: 10) {
                VStack(spacing: 8) {
                    trafficMetric("代理上传", icon: .upload, value: DashboardStatus.rateParts(rates?[0]), color: DashboardTheme.proxyUpload)
                    trafficMetric("直连上传", icon: .upload, value: DashboardStatus.rateParts(rates?[2]), color: DashboardTheme.directUpload)
                }
                Rectangle().fill(DashboardTheme.line).frame(width: 0.5, height: 42)
                VStack(spacing: 8) {
                    trafficMetric("代理下载", icon: .download, value: DashboardStatus.rateParts(rates?[1]), color: DashboardTheme.proxyDownload)
                    trafficMetric("直连下载", icon: .download, value: DashboardStatus.rateParts(rates?[3]), color: DashboardTheme.directDownload)
                }
            }
            rule
            Text("本月节点累计").font(AppFont.size(13))
            HStack(spacing: 10) {
                trafficMetric("代理本月上传", icon: .upload, value: DashboardStatus.amountParts(data.status?.statisticsEnabled == true ? node?.totalUp : nil),
                              color: DashboardTheme.proxyUpload)
                Rectangle().fill(DashboardTheme.line).frame(width: 0.5, height: 22)
                trafficMetric("代理本月下载", icon: .download, value: DashboardStatus.amountParts(data.status?.statisticsEnabled == true ? node?.totalDown : nil),
                              color: DashboardTheme.proxyDownload)
            }
        }.padding(12).dashboardPanel()
            .help(DashboardStatus.trafficDescription(state: state, enabled: data.status?.trafficEnabled, hasSample: rates != nil)
                + "；第一行青／紫为代理上传／下载，第二行绿／橙为直连上传／下载。直连仅包含经过 Xray 的流量；节点累计仅统计当前节点当月的代理流量，每月自动清零。")
    }
    private func trafficMetric(_ title: String, icon: ControlAsset, value: DashboardMetricValue, color: Color) -> some View {
        DashboardTrafficMetric(title: title, icon: icon, value: value, color: color)
    }
}

struct DashboardTrafficMetric: View {
    let title: String
    let icon: ControlAsset
    let value: DashboardMetricValue
    let color: Color
    var body: some View {
        HStack(spacing: 6) {
            RealityGlyph(asset: icon, size: 14, color: color)
                .frame(width: 14, height: 20)
            DashboardNumericText(text: value.number, size: 14, color: DashboardTheme.text)
                .frame(maxWidth: .infinity, alignment: .trailing)
            Text(value.unit).frame(width: 43, alignment: .trailing)
        }.font(AppFont.size(14)).monospacedDigit().lineLimit(1)
            .foregroundStyle(DashboardTheme.muted).frame(maxWidth: .infinity).frame(height: 22)
            .accessibilityElement(children: .ignore).accessibilityLabel(title + " " + value.text)
            .help(title + "：" + value.text)
    }
}

struct RecentConnectionsCard: View {
    @StateObject private var rowScheduler = RecentRowFlipScheduler()
    let connections: [RecentConnection]
    let coreRunning: Bool
    var dataReady = true
    var body: some View {
        DashboardDataCard(value: connections, idle: [], active: coreRunning,
                          ready: dataReady && !connections.isEmpty, slot: 2, contentWhileHidden: true) { displayed, presentedActive in
            rows(displayed, active: presentedActive)
        }
    }
    static let maxVisibleRows = 7
    static let cardPadding: CGFloat = 6
    static let rowSpacing: CGFloat = 4
    private func rows(_ connections: [RecentConnection], active: Bool) -> some View {
        GeometryReader { geometry in
            if connections.isEmpty {
                Text(coreRunning ? "等待新的连接记录" : "开启代理后显示连接")
                    .font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(Self.cardPadding)
            } else {
                let filled = Array(connections.prefix(Self.maxVisibleRows))
                let totalGap = Self.rowSpacing * CGFloat(Self.maxVisibleRows - 1)
                let rawHeight = max(0, (geometry.size.height - 2 * Self.cardPadding - totalGap) / CGFloat(Self.maxVisibleRows))
                // Snap row height to an exact Retina half-point so all 7 rows share identical
                // bounds.height (no 0.5pt rounding jitter amplified across rowOffset -3...+3)
                // and mirror any sub-pixel remainder equally into horizontal padding.
                let rowHeight = floor(rawHeight * 2) / 2
                let stackHeight = rowHeight * CGFloat(Self.maxVisibleRows) + totalGap
                let edgeMargin = max(Self.cardPadding, (geometry.size.height - stackHeight) / 2)
                VStack(spacing: Self.rowSpacing) {
                    // Always render all 7 fixed slots so existing rows never shift vertically;
                    // unfilled trailing slots display empty 3D wells until connections arrive.
                    ForEach(0..<Self.maxVisibleRows, id: \.self) { index in
                        let connection = index < filled.count ? filled[index] : nil
                        RecentConnectionRow(connection: connection, slot: index,
                                            rowOffset: CGFloat(index) - CGFloat(Self.maxVisibleRows - 1) / 2,
                                            rowSpacing: Self.rowSpacing,
                                            verticalShift: 0, scheduler: rowScheduler, active: active)
                            .frame(height: rowHeight)
                    }
                }
                .padding(.horizontal, edgeMargin)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            }
        }
        .frame(maxHeight: .infinity)
        .dashboardPanel()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("最近连接")
    }
}

struct RecentConnectionRow: View {
    let connection: RecentConnection?
    let slot: Int
    let rowOffset: CGFloat
    var rowSpacing: CGFloat = RecentConnectionsCard.rowSpacing
    var verticalShift: CGFloat = 0
    let scheduler: RecentRowFlipScheduler
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.dashboardMotionEnabled) private var motion
    @Environment(\.dashboardFlipsEnabled) private var flips
    var body: some View {
        let base = CachedRecentRow(face: connection.map(RecentRowFace.init) ?? .empty,
                                   slot: slot, rowOffset: rowOffset, rowSpacing: rowSpacing, verticalShift: verticalShift,
                                   scheduler: scheduler, motion: motion, flips: flips && active, reduced: reduced)
        if let connection {
            base
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(connection.host + "，" + connection.routeTitle)
                .help(connection.host + ":\(connection.port) · " + connection.routeTitle)
        } else {
            base.accessibilityHidden(true)
        }
    }
}

private extension View {
    func dashboardPanel() -> some View {
        modifier(RealityPanelModifier())
    }
}
