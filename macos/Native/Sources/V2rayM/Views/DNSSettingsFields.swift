import SwiftUI
import V2rayMKit

struct DNSSettingsFields: SettingsFields {
    @Binding var simpleDNS: SettingsValue
    @Binding var dns: SettingsValue
    @Binding var dirty: Bool
    var remotePresets: [String] = []
    var simpleDirty: Bool = true
    var customDirty: Bool = true
    let saveSimple: () -> Void
    let saveCustom: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsFormSection(title: "常规 DNS", subtitle: "关闭自定义 DNS 后生效；保存常规参数不会切换当前 DNS 模式。") {
                Text("当前启用了自定义 DNS；关闭下方自定义 DNS 后，常规参数才会生效。")
                    .foregroundStyle(DashboardTheme.warning).font(AppFont.caption)
                    .opacity(dns["enabled"].flag ? 1 : 0).accessibilityHidden(!dns["enabled"].flag)
                field("直连 DNS", $simpleDNS, "directDNS")
                SettingsFieldRow(title: "远程 DNS") {
                    TextField("", text: text($simpleDNS, "remoteDNS"))
                        .textFieldStyle(RealityTextFieldStyle()).accessibilityLabel("远程 DNS")
                    RealityMenuButton(title: "常用地址", caption: "常用地址", values: remotePresets,
                                      name: { $0 }) { address in
                        text($simpleDNS, "remoteDNS").wrappedValue = address
                    }.frame(width: 90).disabled(remotePresets.isEmpty)
                        .help("选择预设或直接输入自定义 DNS 地址，保存后生效")
                }
                field("引导 DNS（纯 IP）", $simpleDNS, "bootstrapDNS")
                ForEach([("直连解析策略", "strategy4Freedom"), ("代理解析策略", "strategy4Proxy"), ("代理拨号解析策略", "strategy4ProxyDial")], id: \.1) { label, key in
                    choice(label, $simpleDNS, key, ["", "AsIs", "UseIP", "UseIPv4v6", "UseIPv6v4", "UseIPv4", "UseIPv6"])
                }
                toggle("读取系统域名映射", $simpleDNS, "useSystemHosts")
                toggle("添加常用域名映射", $simpleDNS, "addCommonHosts")
                toggle("阻止 AAAA 查询", $simpleDNS, "blockAAAAQuery")
                toggle("启用虚拟 DNS（FakeDNS）", $simpleDNS, "fakeIP")
                toggle("全局使用虚拟 DNS", $simpleDNS, "globalFakeIp").disabled(!simpleDNS["fakeIP"].flag)
                field("虚拟 DNS 地址范围", $simpleDNS, "fakeIPRange").disabled(!simpleDNS["fakeIP"].flag)
                toggle("并行查询", $simpleDNS, "parallelQuery")
                toggle("允许使用过期缓存", $simpleDNS, "serveStale")
                field("直连 DNS 预期 IP", $simpleDNS, "directExpectedIPs")
                multiline("自定义域名映射（hosts 格式）", $simpleDNS, "hosts")
                HStack {
                    Spacer()
                    Button("保存常规 DNS") { saveSimple() }
                        .buttonStyle(HoverButtonStyle(emphasis: simpleDirty ? .primary : .standard))
                        .disabled(!simpleDirty)
                }
            }
            SettingsFormSection(title: "自定义 DNS", subtitle: "分别管理系统代理和原生 TUN 的解析规则。") {
                toggle("启用自定义 DNS", $dns, "enabled")
                toggle("读取系统域名映射", $dns, "useSystemHosts")
                choice("直连域名解析策略", $dns, "domainStrategy4Freedom", ["", "AsIs", "UseIP", "UseIPv4v6", "UseIPv6v4", "UseIPv4", "UseIPv6"])
                field("域名 DNS 地址", $dns, "domainDNSAddress")
                multiline("系统代理 DNS（Xray DNS JSON 或 DNS 地址）", $dns, "normalDNS")
                multiline("原生 TUN DNS（Xray DNS JSON 或 DNS 地址）", $dns, "tunDNS")
                Text("TUN 开启时系统 DNS 临时指向虚拟网卡，由 Xray 按以上规则解析；关闭后恢复。这里无需填写虚拟网卡网关。").font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                HStack {
                    Spacer()
                    Button("保存自定义 DNS") { saveCustom() }
                        .buttonStyle(HoverButtonStyle(emphasis: customDirty ? .primary : .standard))
                        .disabled(!customDirty)
                }
            }
        }
    }
}
