import Foundation
import V2rayMDomain

package enum SubscriptionTransfer {
    package static func load(route: SubscriptionRoute, endpoints: ProxyEndpoints?,
                             fetch: (ProxyEndpoints?) async throws -> String) async throws -> String {
        let attempts = try route.attempts(endpoints: endpoints)
        for (index, target) in attempts.enumerated() {
            try Task.checkCancellation()
            do { return try await fetch(target) }
            catch let error as URLError where error.code != .cancelled && index + 1 < attempts.count {
                try Task.checkCancellation()
            }
        }
        throw SubscriptionLimit.proxyUnavailable
    }
}
