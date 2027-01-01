import SwiftUI
import AppKit
import V2rayMKit

enum PageLayout {
    static let gap: CGFloat = 8
}

enum Page: String, CaseIterable, Identifiable {
    case home = "主页", profiles = "节点", logs = "日志", settings = "设置"
    var id: String { rawValue }
    var symbol: RealityNavigationSymbol {
        switch self { case .home: return .home; case .profiles: return .nodes; case .logs: return .logs; case .settings: return .settings }
    }
}

/// Overrides system Reduce Motion for deterministic page-turn tests; production uses the OS environment.
private struct PageTurnReduceMotionOverrideKey: EnvironmentKey { static let defaultValue: Bool? = nil }
extension EnvironmentValues {
    var pageTurnReduceMotionOverride: Bool? {
        get { self[PageTurnReduceMotionOverrideKey.self] }
        set { self[PageTurnReduceMotionOverrideKey.self] = newValue }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @State private var page: Page = .home
    @Environment(\.accessibilityReduceMotion) private var systemReduced
    @Environment(\.pageTurnReduceMotionOverride) private var reduceMotionOverride
    private var reduced: Bool { reduceMotionOverride ?? systemReduced }
    @State private var editorNavigationRequest = 0
    @State private var editorParentExitRequest = 0
    @State private var requestedPage: Page = .home
    @State private var cube = PageCubeNavigation()
    @State private var transitioning = false
    @State private var settingsEditing = false
    @State private var profilesEditing = false
    @State private var profilesDeleting = false
    private var editingContent: Bool { settingsEditing || profilesEditing }
    init(initialPage: Page = .home) { _page = State(initialValue: initialPage) }

    var body: some View {
        RealityWindow {
            VStack(spacing: 0) {
                TitleBarView(page: page, transitioning: transitioning, editingContent: editingContent,
                             onSelectPage: requestNavigation(to:), onReturnHome: returnHome)
                    .environmentObject(model)
                    .zIndex(1)
                PageTurnHost(page: page, navigation: cube) {
                    pageContent(page)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .environment(\.isRealityPage, true)
                        .buttonStyle(HoverButtonStyle())
                }
                .allowsHitTesting(!transitioning)
                .accessibilityHidden(transitioning)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .scrollIndicators(.never)
            .foregroundStyle(DashboardTheme.text)
            .realitySurface(.init(shape: .panel(14), color: NSColor(DashboardTheme.background), depth: 10, level: -20))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .overlay(alignment: .bottomTrailing) {
                NoticeOverlay(notices: model.notices)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        // Expand the entire clipped surface into the title bar. Expanding only
        // its children leaves the clipping mask below them and hides controls.
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: model.homeRequest) { returnHome() }
        .onExitCommand(perform: handleExitCommand)
        .onDisappear { cube.cancel() }
    }

    @ViewBuilder private func pageContent(_ displayedPage: Page) -> some View {
        switch displayedPage {
        case .home:
            HomeDashboard().environmentObject(model)
        case .profiles:
            ProfilesPageView(profileState: model.profileState, editingLocked: $profilesEditing,
                             confirmingDelete: $profilesDeleting,
                             navigationRequest: editorNavigationRequest, parentExitRequest: editorParentExitRequest,
                             navigate: finishNavigation)
                .environmentObject(model)
        case .logs:
            LogsPageView().environmentObject(model)
        case .settings:
            if !model.ready && !settingsEditing {
                ServiceUnavailableView().environmentObject(model)
            } else {
                SettingsPage(navigationLocked: $settingsEditing, navigationRequest: editorNavigationRequest,
                             parentExitRequest: editorParentExitRequest, navigate: finishNavigation)
                    .environmentObject(model)
            }
        }
    }

    private func handleExitCommand() {
        guard !cube.isTurning, !profilesDeleting else { return }
        if editingContent {
            editorParentExitRequest += 1
        } else {
            returnHome()
        }
    }

    private func returnHome() { requestNavigation(to: .home) }

    private func requestNavigation(to target: Page) {
        guard !cube.isTurning, page != target, !profilesDeleting else { return }
        if editingContent {
            // Let the editor handle saving, cancellation and discard confirmation.
            requestedPage = target
            editorNavigationRequest += 1
        } else {
            turn(to: target)
        }
    }

    private func finishNavigation() { turn(to: requestedPage) }

    private func turn(to target: Page) {
        guard !cube.isTurning, page != target else { return }
        func switchContent() {
            settingsEditing = false
            profilesEditing = false
            profilesDeleting = false
            page = target
        }
        guard !reduced else { switchContent(); return }
        transitioning = true
        cube.turn(to: target, mount: switchContent, finished: { transitioning = false })
    }
}

private struct TitleBarView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduced
    let page: Page
    let transitioning: Bool
    let editingContent: Bool
    let onSelectPage: (Page) -> Void
    let onReturnHome: () -> Void
    @State private var homeHovered = false

    var body: some View {
        HStack(spacing: 10) {
            WindowControlButtons().frame(width: 50, height: 24)
            HStack(spacing: 4) {
                ForEach(Page.allCases) { item in
                    RealityNavigationIcon(symbol: item.symbol, selected: page == item,
                                          label: item.rawValue, locked: transitioning) {
                        onSelectPage(item)
                    }
                }
            }.frame(height: 24, alignment: .center)
                .accessibilityElement(children: .contain).accessibilityLabel("页面")
            Spacer(minLength: 8)
            if model.proxyNeedsRecovery {
                Button("恢复代理") { model.recoverProxy() }
                    .buttonStyle(HoverButtonStyle(emphasis: .warning))
                    .disabled(model.busy || model.moduleUpdateActive)
            } else {
                Toggle("系统代理", isOn: Binding(get: { model.desiredMode == .system }, set: { model.toggleProxy($0) }))
                    .toggleStyle(RealityToggleStyle()).fixedSize().disabled(!model.canToggle(.system) || editingContent)
            }
            Toggle("TUN", isOn: Binding(get: { model.desiredMode == .tun }, set: { model.toggleTun($0) }))
                .toggleStyle(RealityToggleStyle()).fixedSize().disabled(!model.canToggle(.tun) || model.tun == nil || editingContent)
        }.controlSize(.small).padding(.horizontal, 12).frame(height: TitleBarGeometry.height)
            .overlay {
                Text("powered by cj")
                    .font(.custom("SnellRoundhand-Bold", size: 17))
                    .foregroundStyle(homeHovered && page != .home ? DashboardTheme.accent : DashboardTheme.graphite)
                    .animation(reduced ? nil : .easeOut(duration: 0.16), value: homeHovered)
                    .shadow(color: .black.opacity(0.95), radius: 0.5, x: 0, y: -1)
                    .shadow(color: .white.opacity(0.16), radius: 0.4, x: 0, y: 1)
                    .overlay {
                        if page != .home {
                            NavigationButton(label: "返回主页", enabled: !transitioning, action: onReturnHome)
                                .onHover { homeHovered = $0 && !transitioning }
                        }
                    }
            }
            .onChange(of: page) { _, new in
                if new == .home { homeHovered = false }
            }
            .onChange(of: transitioning) { _, active in
                if active { homeHovered = false }
            }
            .realitySurface(.init(shape: .dashboard(.titleBar), depth: 4, level: 50))
            .background {
                RealitySurface(style: .init(shape: .panel(TitleBarGeometry.cornerRadius), color: NSColor(white: 0.075, alpha: 1),
                                            depth: 1, level: 44))
                    .offset(y: 1.25).allowsHitTesting(false).accessibilityHidden(true)
            }
            .padding(.horizontal, TitleBarGeometry.sideMargin)
            .padding(.top, TitleBarGeometry.topMargin)
    }
}

private struct ServiceUnavailableView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        ContentUnavailableView {
            RealityLabel(title: model.connecting ? "正在连接本地服务" : "本地服务尚未连接", asset: .desktop)
        } description: {
            Text(model.connecting ? "首次启动可能需要几秒钟。" : "连接后即可管理节点。")
        } actions: {
            if model.connecting { RealityProgressTrack(fraction: nil).frame(width: 140) }
            else { Button("重新连接服务") { Task { await model.connect() } } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ProfilesPageView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var profileState: ProfileListObservation
    @Binding var editingLocked: Bool
    @Binding var confirmingDelete: Bool
    let navigationRequest: Int
    let parentExitRequest: Int
    let navigate: () -> Void
    @State private var selectedProfile: String?
    @State private var importing = false
    @State private var editingProfile: Profile?
    @State private var deletingProfile: Profile?
    private var controlsDisabled: Bool { !model.canMutate }

    var body: some View {
        Group {
            if importing {
                ImportPane(navigationRequest: navigationRequest, parentExitRequest: parentExitRequest,
                           navigate: navigate, close: { importing = false },
                           save: { try await model.importNodes($0) })
                    .environmentObject(model)
            } else if let profile = editingProfile {
                ProfileEditor(profile: profile, navigationRequest: navigationRequest,
                              parentExitRequest: parentExitRequest, navigate: navigate,
                              close: { editingProfile = nil })
                    .environmentObject(model)
            } else if !model.ready {
                ServiceUnavailableView().environmentObject(model)
            } else {
                listContent
            }
        }
        .onChange(of: importing || editingProfile != nil, initial: true) { _, locked in editingLocked = locked }
        .onChange(of: deletingProfile != nil, initial: true) { _, active in confirmingDelete = active }
        .alert("删除节点？", isPresented: Binding(get: { deletingProfile != nil }, set: { if !$0 { deletingProfile = nil } })) {
            Button("取消", role: .cancel) { deletingProfile = nil }
            Button("删除", role: .destructive) { if let item = deletingProfile { model.deleteProfile(item) }; deletingProfile = nil }
        } message: { Text("正在使用的节点被删除时会断开连接。") }
    }

    private var listContent: some View {
        let current = model.status?.currentProfileId.flatMap { $0.isEmpty ? nil : $0 }
            ?? model.profiles.first(where: \.isCurrent)?.id
        let selection = Binding<String?>(get: { selectedProfile ?? current }, set: { selectedProfile = $0 })
        return VStack(spacing: PageLayout.gap) {
            if model.profiles.isEmpty {
                ContentUnavailableView {
                    RealityLabel(title: "还没有节点", asset: .network)
                } description: { Text("导入分享链接或配置，添加你的第一个节点。") }
                actions: {
                    Button("导入节点") { importing = true }
                        .buttonStyle(HoverButtonStyle(emphasis: .primary))
                        .disabled(controlsDisabled)
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                RealityProfileTable(profiles: model.profiles, selection: selection,
                    controlsDisabled: controlsDisabled,
                    select: { model.select($0) }, edit: { editingProfile = $0 },
                    latency: { item in model.run { try await $0.testLatency(item.id) } },
                    delete: { deletingProfile = $0 })
            }
            HStack {
                Text("\(model.profiles.count) 个节点").font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                Button("导入节点") { importing = true }.disabled(controlsDisabled)
                InlineActivityIndicator(active: model.busy)
                Spacer()
                let item = model.profiles.first(where: { $0.id == selection.wrappedValue })
                Button("测试延迟") {
                    if let item { model.run { try await $0.testLatency(item.id) } }
                }
                .disabled(item == nil || controlsDisabled || item?.canTest == false)
                Button("配置节点") { editingProfile = item }
                    .disabled(item == nil || controlsDisabled)
                // Reserve the same label width when there is no selection, without
                // mounting a hidden button in the separate RealityKit scene.
                Text("设为当前节点")
                    .padding(.horizontal, HoverButtonStyle.horizontalPadding)
                    .padding(.vertical, HoverButtonStyle.verticalPadding)
                    .hidden().accessibilityHidden(true)
                    .overlay {
                        if let item {
                            Button(item.isCurrent ? "当前节点" : "设为当前节点") { model.select(item) }
                                .buttonStyle(HoverButtonStyle(emphasis: item.isCurrent ? .standard : .primary))
                                .disabled(controlsDisabled || item.isCurrent)
                        }
                    }
            }.padding(.horizontal, 12).frame(height: TitleBarGeometry.height)
                .realitySurface(.init(shape: .dashboard(.titleBar), depth: 3, level: 18))
        }
        .padding(PageLayout.gap)
    }
}

private struct LogsPageView: View {
    @EnvironmentObject var model: AppModel
    @State private var filterLevel: LogFilterLevel = .all
    @State private var query = ""
    @State private var appliedQuery = ""
    var body: some View {
        VStack(spacing: PageLayout.gap) {
            ObservedLogConsole(state: model.logState, level: filterLevel, query: appliedQuery)
                .padding(3).realityField()
            if !model.ready {
                HStack {
                    Text(model.connecting ? "正在连接本地服务" : "本地服务尚未连接")
                    Spacer()
                    if !model.connecting {
                        Button("重新连接服务") { Task { await model.connect() } }
                            .buttonStyle(HoverButtonStyle(emphasis: .primary))
                    }
                }
                .font(AppFont.caption)
            }
            LogFooterBar(footer: model.logState.document.footerState,
                         filterLevel: $filterLevel, query: $query,
                         onReset: { filterLevel = .all; query = ""; appliedQuery = "" },
                         onJumpToBottom: { model.logState.document.scrollToTail() },
                         onCopy: {
                             let text = model.logState.document.textView.string
                             guard !text.isEmpty else { return }
                             NSPasteboard.general.clearContents()
                             NSPasteboard.general.setString(text, forType: .string)
                             model.message = "已复制 \(model.logState.document.footerState.shownCount) 条日志"
                         })
        }
        .padding(PageLayout.gap)
        .task(id: query) {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { appliedQuery = ""; return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            appliedQuery = query
        }
    }
}

/// Observes only `LogFooterState` so scroll-position updates never trigger a SwiftUI
/// re-evaluation of the log document view.
private struct LogFooterBar: View {
    @ObservedObject var footer: LogFooterState
    @Binding var filterLevel: LogFilterLevel
    @Binding var query: String
    let onReset: () -> Void
    let onJumpToBottom: () -> Void
    let onCopy: () -> Void
    var body: some View {
        let filtering = filterLevel != .all || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        HStack(spacing: 8) {
            Text(filtering ? "\(footer.shownCount) / \(footer.totalCount) 条" : "\(footer.totalCount) 条")
                .font(AppFont.caption).monospacedDigit().foregroundStyle(DashboardTheme.muted)
                .frame(minWidth: 64, alignment: .leading)
            RealityChoice(title: "日志等级", selection: $filterLevel, values: LogFilterLevel.allCases) { $0.rawValue }
                .font(AppFont.caption)
            TextField("过滤日志…", text: $query)
                .font(AppFont.caption)
                .textFieldStyle(RealityTextFieldStyle())
                .frame(width: 168)
                .accessibilityLabel("过滤日志")
            Button("重置", action: onReset)
                .font(AppFont.caption)
                .disabled(!filtering)
            Spacer(minLength: 0)
            Button(footer.followingTail ? "跟随最新" : "回到底部", action: onJumpToBottom)
                .font(AppFont.caption)
                .buttonStyle(HoverButtonStyle(emphasis: footer.followingTail ? .standard : .primary))
                .disabled(footer.followingTail || footer.shownCount == 0)
            Button("复制日志", action: onCopy)
                .font(AppFont.caption)
                .disabled(footer.shownCount == 0)
        }
        .padding(.horizontal, 12).frame(height: TitleBarGeometry.height)
        .realitySurface(.init(shape: .dashboard(.titleBar), depth: 3, level: 18))
    }
}

/// RealityKit-backed overlays must stay free of SwiftUI geometric transitions (`.move`/`.scale`),
/// which animate via Core Animation layers without updating AppKit `RealitySurfaceAnchor` frames.
private struct NoticeOverlay: View {
    @ObservedObject var notices: NoticeObservation
    var body: some View {
        Group {
            if let error = notices.error { notice(error, error: true) }
            else if let message = notices.message { notice(message, error: false) }
        }
        .transaction { $0.animation = nil }
        .frame(maxWidth: 440)
        .padding(.horizontal, 12)
        .padding(.bottom, 52)
        .task(id: notices.message) {
            guard let message = notices.message else { return }
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            if notices.message == message { notices.message = nil }
        }
    }
    private func notice(_ text: String, error: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            RealityGlyph(asset: error ? .warning : .notice, color: error ? DashboardTheme.error : DashboardTheme.accent, level: 107)
            Text(text).font(AppFont.body).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { if error { notices.error = nil } else { notices.message = nil } } label: { RealityGlyph(asset: .close, size: 12, level: 107) }
                .buttonStyle(HoverButtonStyle(plain: true)).help("关闭提示").accessibilityLabel("关闭提示")
        }.padding(12)
            .realityCard(radius: 8, depth: 6, level: 100, edge: error ? DashboardTheme.error : DashboardTheme.accent)
    }
}
