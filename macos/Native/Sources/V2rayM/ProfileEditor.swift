import SwiftUI
import V2rayMKit

struct ProfileEditor: View {
    let profile: Profile
    @EnvironmentObject private var model: AppModel
    var homeRequest = 0
    var didLoad: (() -> Void)?
    var goHome: (() -> Void)?
    private enum Navigation { case list, home, reload }
    @State private var navigation = Navigation.list
    @State private var needsReload = false
    let close: () -> Void
    @State private var value = SettingsValue.object([:])
    @State private var original = SettingsValue.object([:])
    @State private var loaded = false
    @State private var saving = false
    @State private var result = ""
    @State private var failed = false
    @State private var discard = false
    @State private var section = "基本信息"
    private var dirty: Bool { loaded && value != original }
    private var simple: Bool { !["custom", "outbound", "policygroup", "proxychain"].contains(value["configType"].text.lowercased()) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button { request(.list) } label: {
                    RealityLabel(title: "节点", asset: .back)
                }.disabled(saving)
                Divider().frame(height: 20)
                Text("配置节点").font(AppFont.title)
                Text(profile.remarks).font(AppFont.caption).foregroundStyle(DashboardTheme.muted).lineLimit(1)
                Spacer()
                Text(dirty ? "未保存" : "").font(AppFont.caption).foregroundStyle(DashboardTheme.warning).frame(width: 56)
            }
            Divider()
            if loaded {
                if simple {
                    RealitySegments(title: "配置分类", selection: $section, options: ["基本信息", "传输与 TLS", "扩展配置"])
                }
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 12) {
                        if !simple {
                            Text("此节点使用完整配置或节点组。可修改名称和城市，协议内容请通过重新导入更新。")
                            field("节点名称", "remarks")
                            field("城市名称", "city", placeholder: "未知")
                        } else if section == "基本信息" {
                            field("节点名称", "remarks")
                            field("城市名称", "city", placeholder: "未知")
                            LabeledContent("协议", value: profile.protocol.uppercased())
                            field("服务器", "address")
                            field("端口", "port")
                            field("用户名称", "username")
                            HStack { Text("密码 / UUID").frame(width: 110, alignment: .leading)
                                SecureField("密码 / UUID", text: binding("password")) }
                        } else if section == "传输与 TLS" {
                            field("传输方式", "network")
                            extraField("Host", key: "Host")
                            extraField("路径", key: "Path")
                            if value["network"].text == "xhttp" { extraField("XHTTP 模式", key: "XhttpMode") }
                            if value["network"].text == "grpc" {
                                extraField("服务名称", key: "GrpcServiceName")
                                extraField("Authority", key: "GrpcAuthority")
                            }
                            Text("传输方式例如 raw、xhttp、ws、grpc；更多参数在扩展配置中修改。")
                                .font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                            field("安全类型", "streamSecurity")
                            field("SNI", "sni")
                            field("ALPN", "alpn")
                            field("指纹", "fingerprint")
                            field("Reality 公钥", "publicKey")
                            field("Short ID", "shortId")
                            if value["streamSecurity"].text == "tls" {
                                field("证书校验名称", "verifyPeerCertByName")
                                if value["cert"].text.isEmpty { field("证书 SHA-256", "certSha") }
                                else { Text("此节点使用已导入的 PEM 证书校验对端。").font(AppFont.caption).foregroundStyle(DashboardTheme.muted) }
                                if ["true","1"].contains(value["allowInsecure"].text.lowercased()) {
                                    Text("已保留旧版“允许不安全证书”标记。当前 Xray 仍会校验证书。")
                                        .font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                                }
                            }
                        } else {
                            Text("协议扩展（JSON）").foregroundStyle(DashboardTheme.muted)
                            TextEditor(text: binding("protoExtra")).scrollIndicators(.never).scrollContentBackground(.hidden).padding(5).modifier(RealityEditorSurface()).frame(height: 115)
                            Text("传输扩展（JSON，包括 XHTTP 模式、路径、Host 和 extra）").foregroundStyle(DashboardTheme.muted)
                            TextEditor(text: binding("transportExtra")).scrollIndicators(.never).scrollContentBackground(.hidden).padding(5).modifier(RealityEditorSurface()).frame(height: 145)
                        }
                    }.textFieldStyle(RealityTextFieldStyle()).padding(2)
                }.scrollIndicators(.never).realityClipped().disabled(saving)
            } else {
                Spacer()
                if failed { Button("重新加载") { Task { await load() } } }
                else { RealityBusyIndicator() }
            }
            Spacer(minLength: 0)
            Divider()
            HStack {
                Text(result).font(AppFont.caption).foregroundStyle(failed ? DashboardTheme.warning : DashboardTheme.muted)
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                InlineActivityIndicator(active: saving)
                if needsReload && loaded {
                    Button("重新载入") { request(.reload) }.disabled(saving)
                }
                Button("保存节点") { Task { await save() } }
                    .disabled(!loaded || saving || !model.ready || model.busy || model.moduleUpdateActive || !dirty)
            }.frame(height: 32)
        }.padding(16).frame(maxWidth: .infinity, maxHeight: .infinity).font(AppFont.body)
            .buttonStyle(HoverButtonStyle())
            .task { await load(); if !Task.isCancelled { didLoad?() } }
            .onChange(of: homeRequest) { request(.home) }
            .confirmationDialog("放弃未保存的修改？", isPresented: $discard) {
                Button("放弃修改", role: .destructive) { finishReturn() }
                Button("继续编辑", role: .cancel) {}
            }
    }
    private func request(_ destination: Navigation) {
        guard !saving else { return }
        navigation = destination
        if dirty { discard = true } else { finishReturn() }
    }
    private func finishReturn() {
        switch navigation {
        case .list: close()
        case .home: (goHome ?? close)()
        case .reload: Task { saving = true; await load(); saving = false }
        }
    }
    private func binding(_ key: String) -> Binding<String> {
        Binding(get: { value[key].text }, set: { value[key] = .string($0) })
    }
    private func extraField(_ label: String, key: String) -> some View {
        HStack {
            Text(label).frame(width: 110, alignment: .leading)
            TextField(label, text: Binding(get: {
                let extra = try? SettingsValue.parse(value["transportExtra"].text)
                return extra?[key].text ?? ""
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
        HStack { Text(label).frame(width: 110, alignment: .leading); TextField(label, text: binding(key), prompt: Text(placeholder ?? label)) }
    }
    @MainActor private func load() async {
        failed = false; result = ""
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
