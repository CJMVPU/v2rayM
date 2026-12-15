import Combine
import AppKit
import SwiftUI
import RealityKit

/// Immutable rendering resources can outlive a page, up to a per-window limit.
@MainActor final class WindowResourceCache<Key: Hashable, Value> {
    let limit: Int
    var values: [Key: Value] = [:]
    private var order: [Key] = []

    init(limit: Int) { self.limit = limit }

    func value(for key: Key, make: () throws -> Value) rethrows -> Value {
        if let cached = values[key] {
            if let index = order.firstIndex(of: key), index != order.count - 1 {
                order.remove(at: index)
                order.append(key)
            }
            return cached
        }
        let result = try make()
        if order.count == limit, !order.isEmpty { values.removeValue(forKey: order.removeFirst()) }
        order.append(key)
        values[key] = result
        return result
    }
}
