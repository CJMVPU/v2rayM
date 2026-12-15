import Foundation

/// Canonical persisted `ConfigType` IDs and protocol capabilities.
/// Persisted integer raw values match the upstream SQLite schema and must never be renumbered.
enum NodeKind: Int64, CaseIterable, Sendable {
    case vMess = 1
    case custom = 2
    case shadowsocks = 3
    case socks = 4
    case vless = 5
    case trojan = 6
    case hysteria2 = 7
    case tuic = 8
    case wireGuard = 9
    case http = 10
    case anytls = 11
    case naive = 12
    case outbound = 13
    case masque = 14
    case policyGroup = 101
    case proxyChain = 102

    private static let byCanonicalName: [String: NodeKind] = Dictionary(
        uniqueKeysWithValues: allCases.map { ($0.canonicalName, $0) }
    )

    init?(canonicalName: String) {
        guard let found = Self.byCanonicalName[canonicalName] else { return nil }
        self = found
    }

    var canonicalName: String {
        switch self {
        case .vMess: "vMess"
        case .custom: "custom"
        case .shadowsocks: "shadowsocks"
        case .socks: "socks"
        case .vless: "vless"
        case .trojan: "trojan"
        case .hysteria2: "hysteria2"
        case .tuic: "tuic"
        case .wireGuard: "wireGuard"
        case .http: "http"
        case .anytls: "anytls"
        case .naive: "naive"
        case .outbound: "outbound"
        case .masque: "masque"
        case .policyGroup: "policyGroup"
        case .proxyChain: "proxyChain"
        }
    }

    /// Lowercase transfer scheme/name used in share links and `v2rayn://` inner URIs.
    var transferName: String? {
        switch self {
        case .vMess: "vmess"
        case .shadowsocks: "ss"
        case .socks: "socks"
        case .vless: "vless"
        case .trojan: "trojan"
        case .hysteria2: "hysteria2"
        case .wireGuard: "wireguard"
        case .http: "http"
        case .masque: "masque"
        case .outbound: "outbound"
        case .policyGroup: "policygroup"
        case .proxyChain: "proxychain"
        case .custom, .tuic, .anytls, .naive: nil
        }
    }

    var isOrdinaryXray: Bool {
        switch self {
        case .vMess, .shadowsocks, .socks, .vless, .trojan, .hysteria2, .wireGuard, .http, .masque: true
        default: false
        }
    }

    var isGroup: Bool { self == .policyGroup || self == .proxyChain }

    var dependsOnGraph: Bool { isGroup || self == .outbound }

    var supportsXray: Bool { isOrdinaryXray || self == .custom || self == .outbound || isGroup }

    var supportsDirectLatencyTest: Bool {
        switch self {
        case .custom, .outbound, .policyGroup, .proxyChain: false
        default: true
        }
    }

    static let ordinaryTransferKinds: [Int64: String] = Dictionary(
        uniqueKeysWithValues: allCases.compactMap { kind in
            kind.isOrdinaryXray ? kind.transferName.map { (kind.rawValue, $0) } : nil
        }
    )

    static let groupTransferKinds: [Int64: String] = [
        NodeKind.policyGroup.rawValue: "policygroup",
        NodeKind.proxyChain.rawValue: "proxychain",
    ]

    static let fileTransferKinds: [Int64: String] = [
        NodeKind.outbound.rawValue: "outbound",
    ]
}
