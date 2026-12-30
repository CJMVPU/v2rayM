import SwiftUI
import V2rayMKit

struct RoutingSettingsFields: SettingsFields {
    let routes: [SettingsValue]
    let profiles: [Profile]
    @Binding var route: SettingsValue
    @Binding var rules: [SettingsValue]
    @Binding var routeID: String
    @Binding var ruleIndex: Int
    @Binding var dirty: Bool
    let select: (SettingsValue) -> Void
    let create: () -> Void
    let delete: () -> Void
    let activate: () -> Void
    let importRoutes: () -> Void
    let applyPreset: (String) -> Void
    @State private var preset = "default"
    private let regions = ["default":"默认", "russia":"俄罗斯", "iran":"伊朗"]
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsFormSection(title: "路由方案", subtitle: "保存修改后可切换或启用方案。") {
                SettingsFieldRow(title: "当前编辑方案") {
                    RealityChoice(title: "方案", selection: Binding(get: { routeID }, set: { id in
                        guard let item = routes.first(where: { $0["id"].text == id }) else { return }
                        select(item)
                    }), values: (routeID.isEmpty ? [""] : []) + routes.map { $0["id"].text }) { id in
                        routes.first { $0["id"].text == id }.map { settingsRouteLabel($0["remarks"].text) } ?? "新方案"
                    }.disabled(dirty)
                }
                HStack {
                    Spacer()
                    Button("新增") { create() }.disabled(dirty)
                    Button("复制") { routeID = ""; route["remarks"] = .string(route["remarks"].text + " 副本"); dirty = true }.disabled(dirty)
                    Button("删除") { delete() }
                        .buttonStyle(HoverButtonStyle(emphasis: .destructive))
                        .disabled(routeID.isEmpty || dirty)
                    Button(route["isActive"].flag ? "当前方案" : "设为当前") { activate() }
                        .buttonStyle(HoverButtonStyle(emphasis: route["isActive"].flag ? .standard : .primary))
                        .disabled(routeID.isEmpty || dirty || route["isActive"].flag)
                }
                field("方案名称", $route, "remarks")
                choice("方案域名策略（默认继承）", $route, "domainStrategy", ["", "AsIs", "IPIfNonMatch", "IPOnDemand"])
            }
            SettingsFormSection(title: "预设", subtitle: "地区预设会更新 DNS、路由方案和 Geo 规则文件，并重新连接当前节点。") {
                SettingsFieldRow(title: "地区") {
                    RealityChoice(title: "地区", selection: $preset, values: ["default","russia","iran"]) { regions[$0] ?? $0 }
                }
                HStack {
                    Spacer()
                    Button("导入路由方案") { importRoutes() }.disabled(dirty)
                    Button("应用地区预设") { applyPreset(preset) }.disabled(dirty)
                }
            }
            SettingsFormSection(title: "匹配规则", subtitle: "规则按从上到下的顺序匹配，调整顺序后需要保存。") {
                HStack {
                    Text("\(rules.count) 条规则").font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                    Spacer()
                    Button("添加规则") {
                        rules.append(.object(["id": .string(UUID().uuidString), "remarks": .string("新规则"), "enabled": .bool(true), "outboundTag": .string("proxy"), "type": .string("field")]))
                        ruleIndex = rules.count - 1; dirty = true
                    }
                }
                if rules.indices.contains(ruleIndex) {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 4) {
                            ForEach(Array(rules.indices), id: \.self) { index in
                                let item = rules[index]
                                let isSelected = index == ruleIndex
                                let isEnabled = item["enabled"].flag
                                let tag = item["outboundTag"].text
                                let outboundTitle = settingsOptionLabel(tag.isEmpty ? "proxy" : tag)
                                let title = item["remarks"].text.isEmpty ? outboundTitle : item["remarks"].text
                                Button { ruleIndex = index } label: {
                                    HStack(spacing: 8) {
                                        Text("\(index + 1).")
                                            .font(AppFont.caption).monospacedDigit()
                                            .foregroundStyle(isSelected ? DashboardTheme.accent : DashboardTheme.muted)
                                            .frame(width: 24, alignment: .trailing)
                                        RealityGlyph(asset: isEnabled ? .current : .circle, size: 10,
                                                     color: isEnabled ? DashboardTheme.directUpload : DashboardTheme.muted)
                                        Text(title)
                                            .foregroundStyle(isSelected ? DashboardTheme.accent : (isEnabled ? DashboardTheme.text : DashboardTheme.muted))
                                            .lineLimit(1)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                        Text(outboundTitle)
                                            .font(AppFont.caption)
                                            .foregroundStyle(ruleOutboundColor(tag))
                                            .lineLimit(1)
                                    }
                                    .padding(.horizontal, 8).padding(.vertical, 4)
                                    .realitySurface(.init(shape: .panel(5),
                                        color: NSColor(isSelected ? DashboardTheme.primarySurface : DashboardTheme.panel),
                                        depth: 2, level: 24, selected: isSelected))
                                }
                                .buttonStyle(HoverButtonStyle(plain: true))
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                            }
                        }
                        .padding(4)
                        .background(SettingsWheelScroll())
                    }
                    .frame(height: min(168, max(36, CGFloat(rules.count) * 30 + 8)))
                    .realityClipped()
                    .realityField()
                    let rule = Binding<SettingsValue>(get: { rules.indices.contains(ruleIndex) ? rules[ruleIndex] : .null }, set: { if rules.indices.contains(ruleIndex) { rules[ruleIndex] = $0; dirty = true } })
                    HStack {
                        Text("正在编辑第 \(ruleIndex + 1) 条规则")
                            .font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                        Spacer()
                        Button("上移") { rules.swapAt(ruleIndex, ruleIndex - 1); ruleIndex -= 1; dirty = true }.disabled(ruleIndex == 0)
                        Button("下移") { rules.swapAt(ruleIndex, ruleIndex + 1); ruleIndex += 1; dirty = true }.disabled(ruleIndex == rules.count - 1)
                        Button("删除规则") { rules.remove(at: ruleIndex); ruleIndex = max(0, min(ruleIndex, rules.count - 1)); dirty = true }
                            .buttonStyle(HoverButtonStyle(emphasis: .destructive))
                    }
                    toggle("启用规则", rule, "enabled")
                    field("备注", rule, "remarks")
                    outboundChoice(rule)
                    multiline("域名（每行一个，支持 domain:、full:、geosite:）", rule, "domain", array: true)
                    multiline("IP 与网段（每行一项，支持 geoip:）", rule, "ip", array: true)
                    field("目标端口（例如 80,443）", rule, "port")
                    choice("网络", rule, "network", ["", "tcp", "udp", "tcp,udp"])
                    multiline("协议（http、tls、quic，每行一个）", rule, "protocol", array: true)
                    multiline("入站标签（tun：原生 TUN；dns-module：DNS；留空匹配全部）", rule, "inboundTag", array: true)
                } else {
                    Text("还没有规则，点击“添加规则”开始配置。").font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
                }
            }
        }
    }
    private enum OutboundChoice: Hashable {
        case builtin(String), profile(String), unresolved(String)
    }

    private func ruleOutboundColor(_ tag: String) -> Color {
        switch tag.lowercased() {
        case "", "proxy": return DashboardTheme.proxyUpload
        case "direct": return DashboardTheme.directUpload
        case "block": return DashboardTheme.error
        default: return DashboardTheme.warning
        }
    }

    private func outboundChoice(_ rule: Binding<SettingsValue>) -> some View {
        let targets = profiles.filter { $0.coreType.lowercased() == "xray" && $0.protocol.lowercased() != "custom" }
        let byID = Dictionary(targets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let standard = ["proxy", "direct", "block"]
        let value = rule.wrappedValue
        let id = value["outboundProfileId"].text
        let tag = value["outboundTag"].text
        let current: OutboundChoice
        if !id.isEmpty { current = .profile(id) }
        else if standard.contains(tag) || tag.isEmpty { current = .builtin(tag.isEmpty ? "proxy" : tag) }
        else { current = .unresolved(tag) }
        var choices = standard.map(OutboundChoice.builtin) + targets.map { .profile($0.id) }
        if !choices.contains(current) { choices.append(current) }
        return SettingsFieldRow(title: "出口") {
            RealityChoice(title: "出口", selection: Binding(get: { current }, set: { choice in
                var updated = rule.wrappedValue
                switch choice {
                case .builtin(let name):
                    guard case .object(var fields) = updated else { return }
                    fields.removeValue(forKey: "outboundProfileId")
                    fields["outboundTag"] = .string(name)
                    updated = .object(fields)
                case .profile(let id):
                    guard let profile = byID[id] else { return }
                    updated["outboundProfileId"] = .string(id)
                    updated["outboundTag"] = .string(profile.remarks)
                case .unresolved: return
                }
                rule.wrappedValue = updated
            }), values: choices) { choice in
                switch choice {
                case .builtin(let name): return settingsOptionLabel(name)
                case .profile(let id):
                    guard let profile = byID[id] else { return "节点缺失 · " + tag }
                    return profile.remarks + " · " + String(id.suffix(8))
                case .unresolved(let name): return "待确认 · " + name
                }
            }
        }
    }

}
