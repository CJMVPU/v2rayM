import SwiftUI
import V2rayMKit

struct ProfileEditor: View {
    let profile: Profile
    @EnvironmentObject private var model: AppModel
    var navigationRequest = 0
    var parentExitRequest = 0
    var navigate: (() -> Void)?
    private enum Navigation { case list, page, reload }
    @State private var exit = EditorExit(Navigation.list)
    @State private var needsReload = false
    let close: () -> Void
    @State private var value = SettingsValue.object([:])
    @State private var original = SettingsValue.object([:])
    @State private var loaded = false
    @State private var saving = false
    @State private var result = ""
    @State private var failed = false
    @State private var section = "基本信息"
    @State private var showPassword = false
    private var dirty: Bool { loaded && value != original }
    private var simple: Bool { !["custom", "outbound", "policygroup", "proxychain"].contains(value["configType"].text.lowercased()) }
    private static let networkPresets = ["raw", "xhttp", "ws", "grpc", "httpupgrade"]
    private static let securityPresets = ["", "tls", "reality"]

    var body: some View {
        InlineEditorScaffold(
            backTitle: "节点", backHelp: "返回节点列表",
            title: "配置节点", subtitle: profile.remarks,
            dirty: dirty, working: saving,
            statusText: result, statusIsError: failed,
            confirmingDiscard: $exit.confirming,
            onBack: { request(.list) },
            onConfirmDiscard: finishReturn
        ) {
            if loaded {
                if simple {
                    RealitySegments(title: "配置分类", selection: $section, options: ["基本信息", "传输与 TLS", "扩展配置"])
                        .disabled(saving)
                }
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        if !simple {
                            SettingsFormSection(title: "节点信息", subtitle: "此节点使用完整配置或节点组。可修改名称和城市，协议内容请通过重新导入更新。") {
                                field("节点名称", "remarks")
                                field("城市名称", "city", placeholder: "未知")
                            }
                        } else if section == "基本信息" {
                            SettingsFormSection(title: "基本信息", subtitle: "管理节点名称、服务器地址与鉴权凭据。") {
                                field("节点名称", "remarks")
                                field("城市名称", "city", placeholder: "未知")
                                HStack {
                                    Text("协议").frame(width: 110, alignment: .leading)
                                    Text(profile.protocol.uppercased()).foregroundStyle(DashboardTheme.muted)
                                    Spacer()
                                }.frame(minHeight: 24)
                                field("服务器", "address")
                                field("端口", "port")
                                field("用户名称", "username")
                                HStack {
                                    Text("密码 / UUID").frame(width: 110, alignment: .leading)
                                    if showPassword {
                                        TextField("密码 / UUID", text: binding("password"))
                                    } else {
                                        SecureField("密码 / UUID", text: binding("password"))
                                    }
                                    Button(showPassword ? "隐藏" : "显示") { showPassword.toggle() }
                                        .font(AppFont.caption)
                                        .frame(width: 46)
                                }
                            }
                        } else if section == "传输与 TLS" {
                            let parsedTransport = try? SettingsValue.parse(value["transportExtra"].text)
                            SettingsFormSection(title: "传输方式", subtitle: "传输方式例如 raw、xhttp、ws、grpc；更多参数在扩展配置中修改。") {
                                presetField("传输方式", "network", presets: Self.networkPresets) { $0 }
                                extraField("Host", key: "Host", cached: parsedTransport)
                                extraField("路径", key: "Path", cached: parsedTransport)
                                if value["network"].text == "xhttp" {
                                    extraField("XHTTP 模式", key: "XhttpMode", cached: parsedTransport)
                                }
                                if value["network"].text == "grpc" {
                                    extraField("服务名称", key: "GrpcServiceName", cached: parsedTransport)
                                    extraField("Authority", key: "GrpcAuthority", cached: parsedTransport)
                                }
                            }
                            SettingsFormSection(title: "传输安全", subtitle: "配置 TLS 或 Reality 校验参数。") {
                                presetField("安全类型", "streamSecurity", presets: Self.securityPresets) { $0.isEmpty ? "无" : $0 }
                                let security = value["streamSecurity"].text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                                if security.isEmpty {
                                    Text("当前未启用 TLS 或 Reality；如需配置 SNI、指纹或 Reality 参数，请先选择安全类型。")
                                        .font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                                } else {
                                    field("SNI", "sni")
                                    if security != "reality" {
                                        field("ALPN", "alpn")
                                    }
                                    field("指纹", "fingerprint")
                                    if security != "tls" {
                                        field("Reality 公钥", "publicKey")
                                        field("Short ID", "shortId")
                                    }
                                    if security == "tls" {
                                        field("证书校验名称", "verifyPeerCertByName")
                                        if value["cert"].text.isEmpty { field("证书 SHA-256", "certSha") }
                                        else { Text("此节点使用已导入的 PEM 证书校验对端。").font(AppFont.caption).foregroundStyle(DashboardTheme.muted) }
                                        if ["true", "1"].contains(value["allowInsecure"].text.lowercased()) {
                                            Text("已保留旧版“允许不安全证书”标记。当前 Xray 仍会校验证书。")
                                                .font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                                        }
                                    }
                                }
                            }
                        } else {
                            SettingsFormSection(title: "扩展配置", subtitle: "编辑原始协议扩展与传输扩展 JSON。") {
                                Text("协议扩展（JSON）").font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                                TextEditor(text: binding("protoExtra")).font(AppFont.caption).scrollIndicators(.never).scrollContentBackground(.hidden).padding(5).modifier(RealityEditorSurface()).frame(height: 115)
                                Text("传输扩展（JSON，包括 XHTTP 模式、路径、Host 和 extra）").font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                                TextEditor(text: binding("transportExtra")).font(AppFont.caption).scrollIndicators(.never).scrollContentBackground(.hidden).padding(5).modifier(RealityEditorSurface()).frame(height: 145)
                            }
                        }
                    }.textFieldStyle(RealityTextFieldStyle()).padding(2).background(SettingsWheelScroll())
                }.scrollIndicators(.never).realityClipped().disabled(saving)
            } else {
                Spacer()
                if failed { Button("重新加载") { Task { await load() } }.frame(maxWidth: .infinity) }
                else { RealityLoadingPlaceholder(title: "正在加载节点配置…") }
                Spacer()
            }
        } footerActions: {
            if needsReload && loaded {
                Button("重新载入") { request(.reload) }.disabled(saving)
            }
            Button("保存节点") { Task { await save() } }
                .buttonStyle(HoverButtonStyle(emphasis: .primary))
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!loaded || saving || !model.canMutate || !dirty)
        }
        .task { await load() }
        .onChange(of: navigationRequest) { request(.page) }
        .onChange(of: parentExitRequest) { request(.list) }
    }

    private func request(_ destination: Navigation) {
        if exit.request(destination, dirty: dirty, blocked: saving) { finishReturn() }
    }

    private func finishReturn() {
        switch exit.destination {
        case .list: close()
        case .page: (navigate ?? close)()
        case .reload: Task { saving = true; await load(); saving = false }
        }
    }

    private func binding(_ key: String) -> Binding<String> {
        Binding(get: { value[key].text }, set: { value[key] = .string($0) })
    }

    private func presetField(_ label: String, _ key: String, presets: [String], title: @escaping (String) -> String) -> some View {
        HStack {
            Text(label).frame(width: 110, alignment: .leading)
            TextField(label, text: binding(key), prompt: Text(label))
            RealityMenuButton(title: "常用" + label, caption: "常用", values: presets,
                              selected: presets.contains(value[key].text) ? value[key].text : nil,
                              name: title) { chosen in
                value[key] = .string(chosen)
            }.frame(width: 68)
        }
    }

    private func extraField(_ label: String, key: String, cached: SettingsValue?) -> some View {
        HStack {
            Text(label).frame(width: 110, alignment: .leading)
            TextField(label, text: Binding(get: {
                cached?[key].text ?? ""
            }, set: { text in
                do {
                    var extra = value["transportExtra"].text.isEmpty ? SettingsValue.object([:]) : try SettingsValue.parse(value["transportExtra"].text)
                    guard case .object = extra else { throw ProfileEditError.invalidExtra }
                    extra[key] = .string(text)
                    value["transportExtra"] = .string(try extra.json())
                } catch { result = "请先在扩展配置中修正传输 JSON。"; failed = true }
            }))
        }
    }

    private func field(_ label: String, _ key: String, placeholder: String? = nil) -> some View {
        HStack {
            Text(label).frame(width: 110, alignment: .leading)
            TextField(label, text: binding(key), prompt: Text(placeholder ?? label))
        }
    }

    @MainActor private func load() async {
        failed = false; result = ""; showPassword = false
        do { value = try await model.profileDocument(id: profile.id); original = value; loaded = true; needsReload = false }
        catch { failed = true; result = error.localizedDescription }
    }

    @MainActor private func save() async {
        guard !saving else { return }
        saving = true; failed = false
        defer { saving = false }
        do {
            let input = simple ? try ProfileDocument(value).validated() : value
            value = try await model.saveProfile(id: profile.id, original: original, edited: input)
            original = value; needsReload = false
            result = "节点已保存；正在使用此节点时会自动应用。"
        } catch {
            if (error as? ClientFailure)?.code == "profile_edit_conflict" { needsReload = true }
            failed = true; result = error.localizedDescription
        }
    }
}
