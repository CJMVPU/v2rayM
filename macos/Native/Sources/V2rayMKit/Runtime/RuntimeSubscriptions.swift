import Foundation
import V2rayMApplication
import V2rayMDomain

extension NativeRuntimeHost {
    private func applySubscription(_ plan: SubscriptionReplacement) async throws {
        guard let running = serving else { try await store.commitSubscription(plan); return }
        let before = try await store.configurationSnapshot()
        let after = try before.replacingSubscription(plan)
        try await applyProfileChange(before: before, after: after, next: running.id) {
            try await store.commitSubscription(plan)
        }
    }

    public func updateSubscriptions(id: String, useProxy: Bool) async throws {
        try requireActive()
        guard tasks.subscriptionUpdate == nil else { throw ClientFailure("subscription_update_busy") }
        let subscriptions = try await (id.isEmpty ? store.subscriptions() : [store.subscription(id: id)])
        let selected = subscriptions.filter { $0.enabled && !$0.url.isEmpty }
        let prefs = try await store.readSettings()["ConstItem"]
        let converter = prefs["SubConvertUrl"].text
        let limits = SubscriptionBudget(nodes: min(100_000, max(1, Int(prefs["SubscriptionNodeLimit"].text) ?? 10_000)))
        guard initialized, !closing, operation == nil, tasks.subscriptionUpdate == nil else { throw ClientFailure("subscription_update_busy") }
        tasks.subscriptionUpdate = Task {
            defer { tasks.subscriptionUpdate = nil }
            for item in selected {
                do {
                    try Task.checkCancellation()
                    let rows = try await SubscriptionDownload.fetch(item, route: useProxy ? .proxyRequired : .direct,
                        proxyEndpoints: serving?.endpoints, converter: converter, limits: limits)
                    try await mutate("applySubscription") {
                        try await store.withSubscriptionReplacement(item, rows: rows, serving: serving?.id) { plan in
                            try await self.applySubscription(plan)
                        }
                    }
                    subscriptionRetry.removeValue(forKey: item.id)
                    history.append(source: "subscription", lines: ["订阅已更新，节点数量 \(rows.count)"])
                } catch {
                    if Task.isCancelled { return }
                    subscriptionRetry[item.id] = Date().addingTimeInterval(300)
                    // Subscription addresses and HTTP error descriptions may contain credentials.
                    let reason: String
                    switch error {
                    case SubscriptionLimit.bytes: reason = "订阅内容超过 16 MiB，已保留原节点"
                    case SubscriptionLimit.nodes: reason = "订阅节点数量超过上限，已保留原节点"
                    case SubscriptionLimit.proxyUnavailable: reason = "代理不可用，订阅稍后重试"
                    default: reason = (error as? ClientFailure)?.code ?? "subscription_update_failed"
                    }
                    history.append(source: "subscription", lines: [reason])
                }
            }
        }
    }

    public func subscriptions() async throws -> [Subscription] {
        try requireActive()
        return try await store.subscriptions()
    }

    public func subscription(id: String) async throws -> Subscription {
        try requireActive()
        return try await store.subscription(id: id)
    }

    public func subscriptionShare(id: String) async throws -> (id: String, url: String) {
        let group = try await subscription(id: id)
        return (group.id, group.url)
    }

    @discardableResult public func saveSubscription(id: String?, _ input: SettingsValue) async throws -> Subscription {
        return try await mutate("saveSubscription") { try await store.saveSubscription(input, id: id) }
    }

    @discardableResult public func deleteSubscription(_ id: String) async throws -> ProfileRemovalResult {
        return try await removeProfiles([], subscription: id)
    }
}
