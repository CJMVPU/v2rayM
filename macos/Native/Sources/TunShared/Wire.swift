import Foundation

public enum HelperIdentity {
    public static let app = "io.github.CJMVPU.v2rayM"
    public static let service = app + ".tun-helper"
    public static let plist = service + ".plist"
    public static let protocolVersion = HelperContract.version
}

@objc public protocol TunHelperProtocol {
    func openTunnel(_ parameters: Data, withReply reply: @escaping @Sendable (Data, FileHandle?) -> Void)
    func request(_ data: Data, withReply reply: @escaping @Sendable (Data) -> Void)
}

public struct HelperRequest: Codable, Sendable {
    public var action: String
    public var sessionToken: String?
    public init(action: String, sessionToken: String? = nil) {
        self.action = action
        self.sessionToken = sessionToken
    }
}

/// A decoded request whose original wire representation has passed the size limit.
public struct DecodedHelperRequest {
    public let request: HelperRequest
    public init(data: Data) throws {
        guard data.count <= HelperContract.wireBytes else { throw HelperFailure("request_too_large") }
        request = try JSONDecoder().decode(HelperRequest.self, from: data)
    }
}

public struct HelperResponse: Codable, Sendable {
    public var success: Bool
    public var code: String
    public var state: String
    public var protocolVersion = HelperIdentity.protocolVersion
    public var supportsTunnelDescriptor: Bool?
    public var supportsTunnelIPv6Address: Bool?
    public var tunnelInterface: String?
    /// Set on an open response when the helper can attest whether it recorded the requested lease.
    public var leaseAccepted: Bool?
    public var forced = false
    public init(success: Bool = true, code: String = "ok", state: String = "idle") {
        self.success = success; self.code = code; self.state = state
    }
}

public struct HelperFailure: Error, CustomStringConvertible {
    public let description: String
    public init(_ code: String) { description = code }
}
