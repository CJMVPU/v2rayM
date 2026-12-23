import Foundation

/// Generates an Xray outbound from a stored node and the user's core settings.
struct XrayOutbound {
    let node: SettingsValue
    let config: SettingsValue
    let protocolOptions: SettingsValue
    let transport: SettingsValue

    init(node: SettingsValue, config: SettingsValue) throws {
        self.node = node
        self.config = config
        func options(_ key: String) throws -> SettingsValue {
            guard !node[key].text.isEmpty else { return .object([:]) }
            guard case .object(let values) = try SettingsValue.parse(node[key].text) else {
                throw ClientFailure("profile_validation_failed")
            }
            return .object(values)
        }
        protocolOptions = try options("protoExtra")
        transport = try options("transportExtra")
    }

    func build(tag: String = "proxy") throws -> SettingsValue {
        let core = node["coreType"]
        guard core == .null || core.text == "xray" else { throw ClientFailure("xray_only_profile_required") }
        guard let port = Int(node["port"].text), (1...65535).contains(port), !node["address"].text.isEmpty else {
            throw ClientFailure("profile_validation_failed")
        }
        let kind = node["configType"].text.lowercased()
        var settings: [String: SettingsValue] = ["address": node["address"], "port": .number(Double(port))]
        switch kind {
        case "vmess", "vless":
            settings["id"] = node["password"]
            settings["email"] = .string("t@t.tt")
            if kind == "vmess" {
                guard UUID(uuidString: node["password"].text) != nil else { throw ClientFailure("profile_validation_failed") }
                settings["alterId"] = .number(Double(Int(protocolOptions["AlterId"].text) ?? 0))
                let security = protocolOptions["VmessSecurity"].text
                settings["security"] = .string(["aes-128-gcm", "chacha20-poly1305", "auto", "none", "zero"].contains(security) ? security : "auto")
            } else {
                guard !node["password"].text.isEmpty else { throw ClientFailure("profile_validation_failed") }
                settings["encryption"] = protocolOptions["VlessEncryption"].optionalValue
                settings["flow"] = protocolOptions["Flow"].nonemptyString
            }
        case "trojan", "shadowsocks":
            settings["password"] = node["password"]
            settings["ota"] = .bool(false)
            settings["level"] = .number(1)
            if kind == "shadowsocks" {
                let method = protocolOptions["SsMethod"].text.lowercased()
                guard Self.shadowsocksMethods.contains(method) else {
                    throw ClientFailure("profile_validation_failed", "当前 Xray 内核不支持此 Shadowsocks 加密方式。")
                }
                guard Self.acceptsShadowsocksPassword(node["password"].text, method: method) else {
                    throw ClientFailure("profile_validation_failed", "Shadowsocks 密钥格式或长度无效。")
                }
                settings["method"] = .string(method)
                if protocolOptions["Uot"].flag { settings["uot"] = .bool(true) }
            }
        case "hysteria2": settings["version"] = .number(2)
        case "masque": break
        case "wireguard":
            settings = try wireGuardSettings(port: port)
        case "socks", "http":
            if !node["username"].text.isEmpty && !node["password"].text.isEmpty {
                settings["user"] = node["username"]
                settings["pass"] = node["password"]
                settings["level"] = .number(1)
                settings["email"] = .string("t@t.tt")
            }
            if kind == "http", !protocolOptions["HttpHeaders"].text.isEmpty {
                settings["headers"] = try SettingsValue.parse(protocolOptions["HttpHeaders"].text)
            }
        default: throw ClientFailure("xray_only_profile_required")
        }
        let stream = try streamSettings()
        if ["vmess", "vless"].contains(kind), node["muxEnabled"].flag, stream["network"].text != "xhttp" {
            var multiplex: [String: SettingsValue] = [:]
            if protocolOptions["Flow"].text.isEmpty {
                if let count = Int(config["Mux4RayItem"]["Concurrency"].text), count > 0 {
                    multiplex["maxInnerConns"] = .number(Double(count))
                }
            } else {
                if let count = Int(config["Mux4RayItem"]["XudpConcurrency"].text), count > 0 {
                    multiplex["xudpMaxInnerConns"] = .number(Double(count))
                }
                if let udp443 = config["Mux4RayItem"]["XudpProxyUDP443"].nonemptyString {
                    multiplex["xudpProxyUDP443"] = udp443
                }
            }
            if !multiplex.isEmpty {
                settings["multiplex"] = .object(multiplex)
            }
        }
        return .object(["tag": .string(tag), "protocol": .string(kind == "hysteria2" ? "hysteria" : kind), "settings": .object(settings),
                        "streamSettings": stream])
    }
}

extension SettingsValue {
    var nonemptyString: SettingsValue? { text.isEmpty ? nil : .string(text) }
    var optionalValue: SettingsValue? { self == .null ? nil : self }
}
