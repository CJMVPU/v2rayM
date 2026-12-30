import Foundation

/// Connection cancellation is independent of its request queue, so invalidation
/// can interrupt staging even while that queue is waiting on a network/tool call.
public final class HelperCancellation {
    private let lock = NSLock()
    private var cancelled = false
    public init() {}
    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}
