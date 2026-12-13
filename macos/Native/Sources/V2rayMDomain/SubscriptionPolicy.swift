package enum DownloadRoute: Sendable {
    case proxyRequired, direct, proxyWithDirectRetry

    package func attempts(endpoints: ProxyEndpoints?) throws -> [ProxyEndpoints?] {
        let first = try endpoint(endpoints)
        return self == .proxyWithDirectRetry && first != nil ? [first, nil] : [first]
    }

    package func endpoint(_ endpoints: ProxyEndpoints?) throws -> ProxyEndpoints? {
        guard self != .direct else { return nil }
        guard let endpoints, let port = endpoints.preferredPort, (1...65535).contains(port) else {
            if self == .proxyWithDirectRetry { return nil }
            throw SubscriptionLimit.proxyUnavailable
        }
        return endpoints
    }
}

package enum SubscriptionLimit: Error { case proxyUnavailable, bytes, nodes }

package struct SubscriptionBudget: Sendable {
    package private(set) var remainingBytes: Int
    package private(set) var remainingNodes: Int
    package init(bytes: Int = 16 * 1024 * 1024, nodes: Int = 10_000) {
        remainingBytes = max(0, bytes)
        remainingNodes = max(0, nodes)
    }
    package mutating func consume(bytes: Int, nodes: Int) throws {
        guard (0...remainingBytes).contains(bytes) else { throw SubscriptionLimit.bytes }
        guard (0...remainingNodes).contains(nodes) else { throw SubscriptionLimit.nodes }
        remainingBytes -= bytes
        remainingNodes -= nodes
    }
}
