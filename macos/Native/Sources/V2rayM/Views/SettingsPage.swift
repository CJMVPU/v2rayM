import SwiftUI
import AppKit
import V2rayMKit

struct SettingsPage: View {
    @EnvironmentObject var model: AppModel
    @Binding var navigationLocked: Bool
    var navigationRequest = 0
    var parentExitRequest = 0
    var navigate: () -> Void = {}
    @State private var pane: SettingsPane?
    private var disabled: Bool { !model.canMutate }
    var body: some View {
        if let pane {
            SettingsEditor(pane: pane, navigationRequest: navigationRequest, parentExitRequest: parentExitRequest,
                           navigate: navigate, close: { self.pane = nil; navigationLocked = false })
                .environmentObject(model)
        } else { overview }
    }
    private var overview: some View {
        GeometryReader { viewport in
            let innerWidth = max(0, viewport.size.width - 2 * PageLayout.gap)
            ScrollView(showsIndicators: false) {
                overviewCards(contentWidth: innerWidth)
                    .frame(minHeight: max(0, viewport.size.height - 2 * PageLayout.gap), alignment: .top)
                    .padding(.horizontal, PageLayout.gap)
                    .background(SettingsWheelScroll())
            }.scrollIndicators(.never).realityClipped().padding(.vertical, PageLayout.gap)
        }
    }

    private func overviewCards(contentWidth: CGFloat) -> some View {
        let splitSpace = max(0, contentWidth - PageLayout.gap)
        let leftWidth = floor(splitSpace * 0.53)
        let rightWidth = max(0, splitSpace - leftWidth)
        return VStack(alignment: .leading, spacing: PageLayout.gap) {
            AdvancedSettingsPanel(select: { pane = $0; navigationLocked = true })
                .environmentObject(model)
            HStack(alignment: .top, spacing: PageLayout.gap) {
                generalAndRoutingCard
                    .frame(width: leftWidth, height: 204)
                ModuleUpdatePanel()
                    .environmentObject(model)
                    .frame(width: rightWidth, height: 204)
            }
            HStack(alignment: .top, spacing: PageLayout.gap) {
                tunHelperCard
                    .frame(width: leftWidth)
                    .frame(minHeight: 172, maxHeight: .infinity)
                dataAndLogsCard
                    .frame(width: rightWidth)
                    .frame(minHeight: 172, maxHeight: .infinity)
            }
        }
        .font(AppFont.body)
    }

    private var generalAndRoutingCard: some View {
        SettingsCard(title: "通用与路由", fillHeight: true, headerAction: {
            Text("快捷切换").font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
        }) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("当前路由方案").font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                    routeSelector
                }
                Rectangle().fill(DashboardTheme.line.opacity(0.45)).frame(height: 0.5)
                LoginItemSettings().environmentObject(model)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }

    @ViewBuilder private var routeSelector: some View {
        if model.routes.isEmpty {
            Text("暂无路由方案")
                .font(AppFont.caption)
                .foregroundStyle(DashboardTheme.muted)
                .frame(maxWidth: .infinity, minHeight: 30, alignment: .center)
                .padding(3)
                .realityField()
        } else if model.routes.count <= 4 {
            HStack(spacing: 4) {
                ForEach(model.routes) { route in
                    routeButton(route, fillWidth: true)
                }
            }
            .padding(3)
            .realityField()
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(model.routes) { route in
                        routeButton(route, fillWidth: false)
                    }
                }.background(SettingsWheelScroll())
            }
            .padding(3)
            .realityField()
        }
    }

    private func routeButton(_ route: RoutingProfile, fillWidth: Bool) -> some View {
        Button {
            guard !route.isActive else { return }
            model.run { try await $0.activateRoute(route.id) }
        } label: {
            RealityLabel(title: settingsRouteLabel(route.remarks),
                         asset: route.isActive ? .current : .circle,
                         color: route.isActive ? DashboardTheme.accent : DashboardTheme.muted)
                .font(AppFont.caption)
                .lineLimit(1)
                .foregroundStyle(route.isActive ? DashboardTheme.accent : DashboardTheme.text)
                .padding(.vertical, 4)
                .frame(maxWidth: fillWidth ? .infinity : nil)
        }
        .buttonStyle(HoverButtonStyle(emphasis: route.isActive ? .primary : .standard))
        .disabled(disabled)
        .accessibilityAddTraits(route.isActive ? [.isSelected] : [])
    }

    private var tunHelperCard: some View {
        let running = model.tun?.isRunning == true
        let ready = model.tun?.helperAvailable == true
        let badgeColor: Color = running || ready ? DashboardTheme.directUpload
            : (model.tun == nil ? DashboardTheme.muted : DashboardTheme.warning)
        let actionTitle = ready || model.tun?.helperCode == "helper_protocol_mismatch" ? "检查与修复" : "安装并授权"
        return SettingsCard(title: "TUN 后台服务", fillHeight: true, headerAction: {
            Text(running ? "运行中" : "已关闭")
                .font(AppFont.caption)
                .foregroundStyle(running ? DashboardTheme.directUpload : DashboardTheme.muted)
        }) {
            HStack(alignment: .center, spacing: 12) {
                RealityGlyph(asset: .shieldCheck, size: 22, color: badgeColor)
                    .frame(width: 44, height: 44)
                    .realityField()
                VStack(alignment: .leading, spacing: 5) {
                    Text(model.tun?.helperDescription ?? "正在检查")
                        .font(AppFont.body)
                        .foregroundStyle(ready ? DashboardTheme.text : badgeColor)
                        .lineLimit(2)
                    Text("签名授权保护 · 关闭后自动恢复网络")
                        .font(AppFont.caption)
                        .foregroundStyle(DashboardTheme.muted)
                        .lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(spacing: 8) {
                    Button { model.authorizeTun() } label: {
                        Text(actionTitle).font(AppFont.caption).frame(width: 84)
                    }
                    .disabled(disabled || running)
                    Button { model.openTunApproval() } label: {
                        Text("后台服务设置").font(AppFont.caption).frame(width: 84)
                    }
                    .disabled(disabled)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }

    private var dataAndLogsCard: some View {
        SettingsCard(title: "日志与数据", fillHeight: true, headerAction: {
            Text("上限 10,000 行").font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
        }) {
            VStack(alignment: .leading, spacing: 10) {
                Text(model.dataDirectory.path)
                    .font(AppFont.caption)
                    .foregroundStyle(DashboardTheme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(model.dataDirectory.path)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .realityField()
                Text("切换代理或 TUN 模式时保留日志历史。")
                    .font(AppFont.caption)
                    .foregroundStyle(DashboardTheme.muted)
                    .lineLimit(1)
                Spacer(minLength: 0)
                HStack(spacing: 8) {
                    Button { pane = .backup; navigationLocked = true } label: {
                        Text("备份与恢复").font(AppFont.caption).frame(maxWidth: .infinity)
                    }
                    .disabled(disabled)
                    Button { NSWorkspace.shared.open(model.dataDirectory) } label: {
                        Text("在访达中打开").font(AppFont.caption).frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
