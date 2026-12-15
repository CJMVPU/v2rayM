import SwiftUI
import V2rayMKit

enum SettingsPane: String, CaseIterable, Identifiable {
    case parameters = "参数设置", routing = "路由设置", dns = "DNS 设置", backup = "备份与恢复"
    var id: String { rawValue }
    var symbol: ControlAsset {
        switch self { case .parameters: return .sliders; case .routing: return .branch; case .dns: return .network; case .backup: return .folder }
    }
    var detail: String {
        switch self { case .parameters: return "监听、嗅探、Xray 与原生 TUN"; case .routing: return "方案、匹配顺序与分流规则"; case .dns: return "常规解析与自定义 DNS"; case .backup: return "节点、路由与设置" }
    }
}

struct AdvancedSettingsPanel: View {
    @EnvironmentObject var model: AppModel
    let select: (SettingsPane) -> Void

    private func accent(for pane: SettingsPane) -> Color {
        switch pane {
        case .parameters: return DashboardTheme.accent
        case .routing: return DashboardTheme.directUpload
        case .dns: return DashboardTheme.proxyDownload
        case .backup: return DashboardTheme.muted
        }
    }

    private func badges(for pane: SettingsPane) -> [(String, Color)] {
        switch pane {
        case .parameters:
            let port = model.status?.runningProxyPort ?? model.status?.configuredProxyPort
            let portText = port.map { "端口 \($0)" } ?? "监听待读取"
            let tunText = model.tun?.isRunning == true ? "TUN 运行中" : "原生 TUN"
            return [(portText, DashboardTheme.muted), (tunText, model.tun?.isRunning == true ? DashboardTheme.directUpload : DashboardTheme.muted)]
        case .routing:
            let active = model.routes.first(where: \.isActive).map { settingsRouteLabel($0.remarks) }
            let primary = active.map { "当前：\($0)" } ?? "未选择方案"
            let count = "\(model.routes.count) 套方案"
            return [(primary, active != nil ? DashboardTheme.accent : DashboardTheme.muted), (count, DashboardTheme.muted)]
        case .dns:
            return [("常规分流", DashboardTheme.muted), ("自定义配置", DashboardTheme.muted)]
        case .backup:
            return []
        }
    }

    var body: some View {
        HStack(spacing: PageLayout.gap) {
            ForEach([SettingsPane.parameters, .routing, .dns]) { item in
                let chips = badges(for: item)
                Button { select(item) } label: {
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(alignment: .center) {
                            RealityGlyph(asset: item.symbol, size: 17, color: accent(for: item))
                                .frame(width: 34, height: 34)
                                .realityField()
                            Spacer(minLength: 0)
                            Text("›")
                                .font(AppFont.size(18))
                                .foregroundStyle(DashboardTheme.muted.opacity(0.65))
                                .accessibilityHidden(true)
                        }
                        Spacer(minLength: 8)
                        Text(item.rawValue)
                            .font(AppFont.size(14))
                            .foregroundStyle(DashboardTheme.text)
                            .lineLimit(1)
                        Text(item.detail)
                            .font(AppFont.caption)
                            .foregroundStyle(DashboardTheme.muted)
                            .lineLimit(1)
                            .padding(.top, 3)
                        Spacer(minLength: 8)
                        HStack(spacing: 6) {
                            ForEach(Array(chips.enumerated()), id: \.offset) { _, chip in
                                Text(chip.0)
                                    .font(AppFont.caption)
                                    .monospacedDigit()
                                    .foregroundStyle(chip.1)
                                    .lineLimit(1)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .realityField()
                            }
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .realityCard()
                }
                .buttonStyle(HoverButtonStyle(plain: true))
                .disabled(!model.canMutate)
            }
        }
        .frame(height: 148)
    }
}

/// Routes to the pane-specific editor so each settings section owns only its own draft state.
struct SettingsEditor: View {
    let pane: SettingsPane
    @EnvironmentObject var model: AppModel
    var navigationRequest = 0
    var parentExitRequest = 0
    var navigate: () -> Void = {}
    let close: () -> Void

    var body: some View {
        switch pane {
        case .parameters:
            ParameterSettingsEditor(navigationRequest: navigationRequest, parentExitRequest: parentExitRequest,
                                    navigate: navigate, close: close).environmentObject(model)
        case .routing:
            RoutingSettingsEditor(navigationRequest: navigationRequest, parentExitRequest: parentExitRequest,
                                  navigate: navigate, close: close).environmentObject(model)
        case .dns:
            DNSSettingsEditor(navigationRequest: navigationRequest, parentExitRequest: parentExitRequest,
                              navigate: navigate, close: close).environmentObject(model)
        case .backup:
            BackupSettingsEditor(navigationRequest: navigationRequest, parentExitRequest: parentExitRequest,
                                 navigate: navigate, close: close).environmentObject(model)
        }
    }
}

@MainActor private final class SettingsPaneSession: ObservableObject {
    @Published var loaded = false
    @Published var working = false
    @Published var result = ""
    @Published var failed = false
    @Published var dirty = false
    @Published var exit = EditorExit(EditorDestination.parent)

    func statusText(ready: Bool) -> String {
        if !ready { return "后台服务未就绪，草稿已保留" }
        if !result.isEmpty { return result }
        return working ? "正在处理…" : "修改后保存，设置将自动应用"
    }

    func requestReturn(_ target: EditorDestination, blocked: Bool = false, onReturn: () -> Void) {
        if exit.request(target, dirty: dirty, blocked: working || blocked) { onReturn() }
    }

    func load(_ work: () async throws -> Void) async {
        working = true; failed = false; result = ""
        defer { working = false }
        do { try await work(); loaded = true }
        catch { result = error.localizedDescription; failed = true }
    }

    func run(success: String = "已保存并应用", afterSuccess: @escaping () -> Bool = { false },
             _ work: @escaping () async throws -> Void) {
        guard !working else { return }
        working = true; result = ""; failed = false
        Task {
            defer { working = false }
            do {
                try await work()
                if result.isEmpty { result = success }
                dirty = afterSuccess()
            } catch {
                result = error.localizedDescription
                failed = true
            }
        }
    }
}

private struct SettingsPaneFrame<Content: View, Footer: View>: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var session: SettingsPaneSession
    let pane: SettingsPane
    let navigationRequest: Int
    let parentExitRequest: Int
    var exitBlocked: Bool = false
    let navigate: () -> Void
    let close: () -> Void
    let reload: () async -> Void
    @ViewBuilder let content: Content
    @ViewBuilder let footer: Footer

    private func finishReturn() {
        if session.exit.destination == .page { navigate() } else { close() }
    }

    var body: some View {
        InlineEditorScaffold(
            backTitle: "返回设置", backHelp: "返回设置总览",
            title: pane.rawValue, subtitle: pane.detail,
            dirty: session.dirty, working: session.working,
            statusText: session.statusText(ready: model.ready), statusIsError: session.failed,
            confirmingDiscard: $session.exit.confirming,
            onBack: { session.requestReturn(.parent, blocked: exitBlocked, onReturn: finishReturn) },
            onConfirmDiscard: finishReturn
        ) {
            if session.loaded {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        content
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 2).background(SettingsWheelScroll())
                }.scrollIndicators(.never).realityClipped().disabled(session.working)
            } else {
                Spacer()
                if session.failed { Button("重新加载") { Task { await reload() } }.frame(maxWidth: .infinity) }
                else { RealityLoadingPlaceholder(title: "正在加载" + pane.rawValue + "…") }
                Spacer()
            }
        } footerActions: {
            if !model.ready {
                Button("重新连接服务") { Task { await model.connect() } }
                    .disabled(session.working || model.connecting)
            }
            footer
        }
        .task { await reload() }
        .onChange(of: navigationRequest) { session.requestReturn(.page, blocked: exitBlocked, onReturn: finishReturn) }
        .onChange(of: parentExitRequest) { session.requestReturn(.parent, blocked: exitBlocked, onReturn: finishReturn) }
    }
}

private struct ParameterSettingsEditor: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var session = SettingsPaneSession()
    @State private var draft = ParameterSettingsDraft()
    let navigationRequest: Int
    let parentExitRequest: Int
    let navigate: () -> Void
    let close: () -> Void

    var body: some View {
        SettingsPaneFrame(session: session, pane: .parameters,
                          navigationRequest: navigationRequest, parentExitRequest: parentExitRequest,
                          navigate: navigate, close: close, reload: load) {
            ParameterSettingsFields(settings: $draft.settings, tunSettings: $draft.tunSettings, dirty: $session.dirty)
        } footer: {
            Button("保存参数", action: save)
                .buttonStyle(HoverButtonStyle(emphasis: .primary))
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!session.loaded || session.working || !session.dirty || !model.canMutate)
        }
    }

    private func load() async {
        await session.load {
            draft.settings = try await model.settingsRead { try await $0.settings() }
            draft.settings["application"] = draft.settings["app"]
            draft.tunSettings = try await model.settingsRead { try await $0.settingsSection(.nativeTun) }
        }
    }

    private func save() {
        session.run {
            // Keep the full snapshot so hidden upstream options survive edits.
            try await model.settingsWrite { try await $0.saveSettings(.apply, draft.submission) }
            draft.settings = try await model.settingsRead { try await $0.settings() }
            draft.settings["application"] = draft.settings["app"]
            draft.tunSettings = try await model.settingsRead { try await $0.settingsSection(.nativeTun) }
        }
    }
}

private struct RoutingSettingsEditor: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var session = SettingsPaneSession()
    @State private var draft = RoutingSettingsDraft()
    @State private var selectActiveAfterPreset = false
    @State private var deleteConfirmation = false
    let navigationRequest: Int
    let parentExitRequest: Int
    let navigate: () -> Void
    let close: () -> Void

    var body: some View {
        SettingsPaneFrame(session: session, pane: .routing,
                          navigationRequest: navigationRequest, parentExitRequest: parentExitRequest,
                          exitBlocked: deleteConfirmation,
                          navigate: navigate, close: close, reload: load) {
            RoutingSettingsFields(
                routes: draft.routes, profiles: model.profiles, route: $draft.route, rules: $draft.rules,
                routeID: $draft.routeID, ruleIndex: $draft.ruleIndex, dirty: $session.dirty,
                select: { item in session.run(success: "已切换方案") { try await loadRoute(item) } },
                create: newRoute, delete: { deleteConfirmation = true },
                activate: {
                    session.run(afterSuccess: { draft.routes.isEmpty }) {
                        try await model.settingsWrite { try await $0.activateRoute(draft.routeID) }
                        try await reloadRoutes()
                    }
                },
                importRoutes: {
                    session.run(success: "路由方案已导入", afterSuccess: { draft.routes.isEmpty }) {
                        try await model.settingsWrite { try await $0.importRoutes() }
                        try await reloadRoutes()
                    }
                },
                applyPreset: { region in
                    session.run(success: "地区预设已应用", afterSuccess: { draft.routes.isEmpty }) {
                        try await model.settingsWrite { try await $0.applyRegion(region) }
                        session.loaded = false
                        selectActiveAfterPreset = true
                        try await reloadRoutes()
                        session.loaded = true
                    }
                }
            )
        } footer: {
            Button("保存方案与规则", action: save)
                .buttonStyle(HoverButtonStyle(emphasis: .primary))
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!session.loaded || session.working || !session.dirty || !model.canMutate)
        }
        .alert("删除这个路由方案？", isPresented: $deleteConfirmation) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                session.run(afterSuccess: { draft.routes.isEmpty }) {
                    try await model.settingsWrite { try await $0.deleteRoute(draft.routeID) }
                    // The write was acknowledged. Only expose another document after its rules load.
                    session.loaded = false
                    try await reloadRoutes()
                    session.loaded = true
                }
            }
        }
    }

    private func load() async {
        await session.load { try await reloadRoutes() }
    }

    private func reloadRoutes() async throws {
        let routes = try await model.settingsRead { try await $0.routeDocuments() }.items
        draft = try await draft.refreshing(routes: routes, preferActive: selectActiveAfterPreset) { id in
            try await model.settingsRead { try await $0.routingRules(id: id) }.items
        }
        selectActiveAfterPreset = false
        session.dirty = routes.isEmpty
    }

    private func loadRoute(_ selected: SettingsValue) async throws {
        draft = try await draft.selecting(selected) { id in
            try await model.settingsRead { try await $0.routingRules(id: id) }.items
        }
        session.dirty = false
    }

    private func newRoute() {
        draft.routeID = ""; draft.route = RoutingDraft.newProfile()
        draft.rules = []; draft.ruleIndex = 0; session.dirty = true
    }

    private func save() {
        session.run {
            guard !draft.route["remarks"].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ClientFailure("routing_name_required")
            }
            let submission = draft.submission()
            let response = try await model.settingsWrite { try await $0.saveRoute(id: draft.savedID, submission) }
            draft.acceptSaved(response)
            session.dirty = false
            do { try await reloadRoutes() }
            catch {
                session.result = "已保存，刷新失败；再次保存会更新同一方案。"
                return
            }
        }
    }
}

private struct DNSSettingsEditor: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var session = SettingsPaneSession()
    @State private var draft = DNSSettingsDraft()
    let navigationRequest: Int
    let parentExitRequest: Int
    let navigate: () -> Void
    let close: () -> Void

    private var hasUnsavedDNS: Bool {
        draft.simpleDNS != draft.savedSimpleDNS || draft.dns != draft.savedCustomDNS
    }

    var body: some View {
        SettingsPaneFrame(session: session, pane: .dns,
                          navigationRequest: navigationRequest, parentExitRequest: parentExitRequest,
                          navigate: navigate, close: close, reload: load) {
            DNSSettingsFields(simpleDNS: $draft.simpleDNS, dns: $draft.dns, dirty: $session.dirty,
                              remotePresets: draft.remotePresets,
                              simpleDirty: draft.simpleDNS != draft.savedSimpleDNS,
                              customDirty: draft.dns != draft.savedCustomDNS,
                              saveSimple: saveSimple, saveCustom: saveCustom)
        } footer: {
            Button("保存当前修改", action: saveModified)
                .buttonStyle(HoverButtonStyle(emphasis: .primary))
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!session.loaded || session.working || !hasUnsavedDNS || !model.canMutate)
        }
    }

    private func load() async {
        await session.load {
            let options = try await model.settingsRead { try await $0.editorResource(.dnsOptions) }
            draft.remotePresets = options["remoteDnsAddresses"].items.map(\.text)
            draft.simpleDNS = try await model.settingsRead { try await $0.settingsSection(.simpleDNS) }
            let profiles = try await model.settingsRead { try await $0.configurationProfiles(.dns) }
            guard let xray = profiles.items.first(where: { $0["coreType"].text.lowercased() == "xray" }) else {
                throw ClientFailure("dns_profile_not_found")
            }
            draft.dns = xray
            draft.savedSimpleDNS = draft.simpleDNS
            draft.savedCustomDNS = draft.dns
        }
    }

    private func saveSimple() {
        session.run(afterSuccess: { hasUnsavedDNS }) {
            try await model.settingsWrite { try await $0.saveSettings(.simpleDNS, draft.simpleDNS) }
            draft.savedSimpleDNS = draft.simpleDNS
        }
    }

    private func saveCustom() {
        session.run(afterSuccess: { hasUnsavedDNS }) {
            try await model.settingsWrite { try await $0.saveConfigurationProfile(.dns, draft.dns) }
            draft.savedCustomDNS = draft.dns
        }
    }

    private func saveModified() {
        session.run(afterSuccess: { hasUnsavedDNS }) {
            if draft.simpleDNS != draft.savedSimpleDNS {
                try await model.settingsWrite { try await $0.saveSettings(.simpleDNS, draft.simpleDNS) }
                draft.savedSimpleDNS = draft.simpleDNS
            }
            if draft.dns != draft.savedCustomDNS {
                try await model.settingsWrite { try await $0.saveConfigurationProfile(.dns, draft.dns) }
                draft.savedCustomDNS = draft.dns
            }
        }
    }
}

private struct BackupSettingsEditor: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var session = SettingsPaneSession()
    @State private var webDAV = SettingsValue.object([:])
    let navigationRequest: Int
    let parentExitRequest: Int
    let navigate: () -> Void
    let close: () -> Void

    var body: some View {
        SettingsPaneFrame(session: session, pane: .backup,
                          navigationRequest: navigationRequest, parentExitRequest: parentExitRequest,
                          navigate: navigate, close: close, reload: load) {
            BackupSettingsFields(settings: $webDAV, dirty: $session.dirty) { message, work in
                session.run(success: message, work)
            }
        } footer: {
            Button("保存 WebDAV 设置", action: save)
                .buttonStyle(HoverButtonStyle(emphasis: .primary))
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!session.loaded || session.working || !session.dirty || !model.canMutate)
        }
    }

    private func load() async {
        await session.load {
            webDAV = try await model.settingsRead { try await $0.settingsSection(.webDAV) }
        }
    }

    private func save() {
        session.run {
            try await model.settingsWrite { try await $0.saveSettings(.webDAV, webDAV) }
            webDAV = try await model.settingsRead { try await $0.settingsSection(.webDAV) }
        }
    }
}
