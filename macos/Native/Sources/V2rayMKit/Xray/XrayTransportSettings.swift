import Foundation

extension XrayOutbound {
    static func commaSeparated(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private func rawHTTPSettings(host: String, path: String, agent: String) -> SettingsValue {
        let agents = [
            "chrome": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/92.0.4515.131 Safari/537.36",
            "firefox": "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:90.0) Gecko/20100101 Firefox/90.0",
            "safari": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/14.1.1 Safari/605.1.15",
            "edge": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/91.0.4472.124 Safari/537.36 Edg/91.0.864.70",
            "none": "",
            "golang": "Go-http-client/1.1",
            "curl": "curl/7.68.0",
        ]
        let resolvedAgent = agents[agent] ?? agent
        let headers: SettingsValue = .object([
            "Host": .array(Self.commaSeparated(host).map(SettingsValue.string)),
            "User-Agent": .array(resolvedAgent.isEmpty ? [] : [.string(resolvedAgent)]),
            "Accept-Encoding": .array([.string("gzip, deflate")]),
            "Connection": .array([.string("keep-alive")]), "Pragma": .string("no-cache")
        ])
        let paths = Self.commaSeparated(path).map(SettingsValue.string)
        return .object(["header": .object(["type": .string("http"), "request": .object([
            "version": .string("1.1"), "method": .string("GET"), "path": .array(paths.isEmpty ? [.string("/")] : paths), "headers": headers
        ])])])
    }

    private func configureKCP(_ stream: inout [String: SettingsValue]) {
        let defaults = config["KcpItem"]
        var values = [String: SettingsValue]()
        for key in ["Mtu", "Tti", "UplinkCapacity", "DownlinkCapacity", "CwndMultiplier", "MaxSendingWindow"] {
            values[key.prefix(1).lowercased() + key.dropFirst()] = defaults[key].optionalValue
        }
        if let mtu = Int(transport["KcpMtu"].text), mtu > 0 { values["mtu"] = .number(Double(mtu)) }
        stream["kcpSettings"] = .object(values)
        let seed = transport["KcpSeed"].text.trimmingCharacters(in: .whitespacesAndNewlines)
        var first: SettingsValue = .object(["type": .string("mkcp-legacy")])
        if !seed.isEmpty { first["settings"]["value"] = .string(seed) }
        var masks = [first]
        let header = transport["KcpHeaderType"].text.trimmingCharacters(in: .whitespacesAndNewlines)
        if ["srtp", "utp", "wechat-video", "dtls", "wireguard", "dns"].contains(header) {
            masks.append(.object(["type": .string("mkcp-legacy"),
                                  "settings": .object(["header": .string(header == "wechat-video" ? "wechat" : header)])]))
        }
        stream["finalmask"] = .object(["udp": .array(masks)])
    }

    func streamSettings() throws -> SettingsValue {
        let requested = node["network"].text
        let network: String
        switch node["configType"].text.lowercased() {
        case "hysteria2": network = "hysteria"
        case "masque": network = "masque"
        default: network = ["", "tcp"].contains(requested) ? "raw" : requested
        }
        var stream: [String: SettingsValue] = ["network": .string(network)]
        let host = transport[network == "grpc" ? "GrpcAuthority" : "Host"].text.trimmingCharacters(in: .whitespacesAndNewlines)
        let basic = config["CoreBasicItem"]
        var options: [String: SettingsValue] = [:]
        if !host.isEmpty { options["host"] = .string(host) }
        options["path"] = transport["Path"].nonemptyString
        switch network {
        case "hysteria":
            stream["hysteriaSettings"] = .object(["version": .number(2), "auth": node["password"]])
            stream["finalmask"] = try hysteriaMask()
        case "masque":
            let login = Data((node["username"].text + ":" + node["password"].text).utf8).base64EncodedString()
            var headers = ["Authorization": SettingsValue.string("Basic " + login)]
            let customHeaders = protocolOptions["MasqueHeaders"].text
            if !customHeaders.isEmpty {
                headers = [:]
                for line in customHeaders.components(separatedBy: .newlines) {
                    guard let split = line.firstIndex(of: ":") else { continue }
                    let key = line[..<split].trimmingCharacters(in: .whitespaces)
                    guard !key.isEmpty else { continue }
                    let value = line[line.index(after: split)...].trimmingCharacters(in: .whitespaces)
                    if let existing = headers.keys.first(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) {
                        headers[existing] = .string((headers[existing]?.text ?? "") + ", " + value)
                    } else { headers[key] = .string(value) }
                }
            }
            var masque: [String: SettingsValue] = [:]
            if !headers.isEmpty { masque["headers"] = .object(headers) }
            masque["path"] = protocolOptions["MasquePath"].nonemptyString
            stream["masqueSettings"] = .object(masque)
        case "ws", "httpupgrade":
            if let agent = basic["DefUserAgent"].nonemptyString {
                options["headers"] = .object(["User-Agent": agent])
            }
            stream[network + "Settings"] = .object(options)
        case "xhttp":
            let mode = transport["XhttpMode"].text
            if ["auto", "packet-up", "stream-up", "stream-one"].contains(mode) { options["mode"] = .string(mode) }
            if !transport["XhttpExtra"].text.isEmpty { options["extra"] = try SettingsValue.parse(transport["XhttpExtra"].text) }
            stream["xhttpSettings"] = .object(options)
        case "grpc":
            let grpc = config["GrpcItem"]
            var fields: [String: SettingsValue] = ["serviceName": .string(transport["GrpcServiceName"].text),
                "multiMode": .bool(transport["GrpcMode"].text == "multi")]
            fields["authority"] = transport["GrpcAuthority"].nonemptyString
            fields["user_agent"] = basic["DefUserAgent"].nonemptyString
            for (input, output) in [("IdleTimeout","idle_timeout"), ("HealthCheckTimeout","health_check_timeout"),
                                    ("PermitWithoutStream","permit_without_stream"), ("InitialWindowsSize","initial_windows_size")] {
                fields[output] = grpc[input].optionalValue
            }
            stream["grpcSettings"] = .object(fields)
        case "raw":
            if transport["RawHeaderType"].text.trimmingCharacters(in: .whitespacesAndNewlines) == "http" {
                stream["rawSettings"] = rawHTTPSettings(host: host, path: transport["Path"].text.trimmingCharacters(in: .whitespacesAndNewlines),
                                                        agent: basic["DefUserAgent"].text)
            }
        case "kcp":
            configureKCP(&stream)
        default: throw ClientFailure("transport_unsupported")
        }
        try applySecurity(to: &stream, host: host)
        if !node["finalmask"].text.isEmpty { stream["finalmask"] = try SettingsValue.parse(node["finalmask"].text) }
        return .object(stream)
    }

    private func hysteriaMask() throws -> SettingsValue {
        let defaults = config["HysteriaItem"]
        func speed(_ key: String) -> Int {
            if let n = Int(protocolOptions[key].text), n >= 0 { return n }
            return Int(defaults[key].text) ?? 0
        }
        let up = speed("UpMbps"), down = speed("DownMbps")
        var quic: [String: SettingsValue] = ["congestion": .string(up > 0 || down > 0 ? "brutal" : "bbr")]
        if up > 0 { quic["brutalUp"] = .string("\(up)mbps") }
        if down > 0 { quic["brutalDown"] = .string("\(down)mbps") }
        var masks: [SettingsValue] = []
        if let password = protocolOptions["SalamanderPass"].nonemptyString {
            var salamander = ["password": SettingsValue.string(password.text.trimmingCharacters(in: .whitespacesAndNewlines))]
            let min = protocolOptions["GeckoMinPacketSize"].text, max = protocolOptions["GeckoMaxPacketSize"].text
            if !min.isEmpty || !max.isEmpty { salamander["packetSize"] = .string(min + "-" + max) }
            masks.append(.object(["type": .string("salamander"), "settings": .object(salamander)]))
        }
        let realm = protocolOptions["Hy2RealmUrl"].text, ports = protocolOptions["Ports"].text
        if !realm.isEmpty {
            guard var url = URLComponents(string: realm), ["realm", "realm+http"].contains(url.scheme),
                  url.host != nil else { throw ClientFailure("profile_validation_failed") }
            let servers = (url.queryItems ?? []).filter { $0.name.lowercased() == "stun" }.compactMap(\.value)
            url.query = nil
            url.fragment = nil
            guard let normalized = url.string else { throw ClientFailure("profile_validation_failed") }
            masks.append(.object(["type": .string("realm"), "settings": .object([
                "url": .string(normalized), "stunServers": .array(servers.map(SettingsValue.string))])]))
        } else if ports.contains(where: { ":-,".contains($0) }) {
            let configured = Int(defaults["HopInterval"].text) ?? 0
            let interval = protocolOptions["HopInterval"].nonemptyString ?? .string(String(configured >= 5 ? configured : 30))
            masks.append(.object(["type": .string("udphop"), "settings": .object([
                "mode": .string("intervallocal,intervalremote"), "interval": interval,
                "remotePorts": .string(ports.replacingOccurrences(of: ":", with: "-"))])]))
        }
        return .object(["quicParams": .object(quic), "udp": .array(masks)])
    }
}
