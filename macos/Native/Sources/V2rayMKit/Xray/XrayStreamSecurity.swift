import Foundation
import Security

extension XrayOutbound {
    func applySecurity(to stream: inout [String: SettingsValue], host: String) throws {
        let basic = config["CoreBasicItem"]
        let fingerprint = node["fingerprint"].nonemptyString ?? basic["DefFingerprint"].optionalValue
        switch node["streamSecurity"].text {
        case "", "none": break
        case "tls":
            var tls: [String: SettingsValue] = [:]
            tls["serverName"] = node["sni"].nonemptyString ?? Self.commaSeparated(host).first.map(SettingsValue.string)
            tls["fingerprint"] = fingerprint
            let protocols = Self.commaSeparated(node["alpn"].text)
            if !protocols.isEmpty {
                tls["alpn"] = .array(protocols.map(SettingsValue.string))
            }
            tls["echConfigList"] = node["echConfigList"].nonemptyString
            tls["verifyPeerCertByName"] = node["verifyPeerCertByName"].nonemptyString
            if !node["cert"].text.isEmpty {
                tls["certificates"] = try Self.certificates(node["cert"].text)
                tls["disableSystemRoot"] = .bool(true)
            } else { tls["pinnedPeerCertSha256"] = node["certSha"].nonemptyString }
            stream["security"] = .string("tls")
            stream["tlsSettings"] = .object(tls)
        case "reality":
            guard !node["publicKey"].text.isEmpty else { throw ClientFailure("profile_validation_failed") }
            var fields: [String: SettingsValue] = ["show": .bool(false), "serverName": .string(node["sni"].text)]
            fields["fingerprint"] = fingerprint
            for key in ["publicKey","shortId","spiderX","mldsa65Verify"] { fields[key] = node[key].optionalValue }
            stream["security"] = .string("reality")
            stream["realitySettings"] = .object(fields)
        default: throw ClientFailure("stream_security_unsupported")
        }
    }

    private static func certificates(_ pem: String) throws -> SettingsValue {
        let begin = "-----BEGIN CERTIFICATE-----", end = "-----END CERTIFICATE-----"
        var input = pem[...]
        var result: [SettingsValue] = []
        while let start = input.range(of: begin) {
            guard let stop = input[start.upperBound...].range(of: end) else { throw ClientFailure("profile_certificate_invalid") }
            let base64 = input[start.upperBound..<stop.lowerBound].filter { !$0.isWhitespace }
            guard let der = Data(base64Encoded: String(base64)), SecCertificateCreateWithData(nil, der as CFData) != nil else {
                throw ClientFailure("profile_certificate_invalid")
            }
            result.append(.object(["usage": .string("verify"),
                                   "certificate": .array([begin, String(base64), end, ""].map(SettingsValue.string))]))
            input = input[stop.upperBound...]
        }
        guard !result.isEmpty else { throw ClientFailure("profile_certificate_invalid") }
        return .array(result)
    }
}
