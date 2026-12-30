import os
import Foundation

/// Retains disconnected sessions until cleanup succeeds. Each attempt is bounded
/// by TunSession's stop deadlines; retries are rate-limited, never dropped.
public final class SessionCleanupCoordinator: Sendable {
    private let queue = DispatchQueue(label: "v2rayM.tun.cleanup", attributes: .concurrent)
    private let pending = OSAllocatedUnfairLock(initialState: Set<UUID>())
    private let retryDelay: TimeInterval

    public init(retryDelay: TimeInterval = 1) { self.retryDelay = retryDelay }

    public func disconnect(id: UUID, cleanup: @escaping @Sendable () -> Bool, completion: @escaping @Sendable () -> Void) {
        guard pending.withLock({ $0.insert(id).inserted }) else { return }
        queue.async {
            self.attempt(id: id, cleanup: cleanup, completion: completion)
        }
    }

    private func attempt(id: UUID, cleanup: @escaping @Sendable () -> Bool, completion: @escaping @Sendable () -> Void) {
        if cleanup() {
            _ = pending.withLock { $0.remove(id) }
            completion()
        } else {
            queue.asyncAfter(deadline: .now() + retryDelay) {
                self.attempt(id: id, cleanup: cleanup, completion: completion)
            }
        }
    }
}
