import Foundation

public final class SlotLimiter {
    private let lock = NSLock()
    private var active = Set<UUID>()
    private let capacity: Int
    public init(capacity: Int = 2) { self.capacity = capacity }
    public func acquire(_ id: UUID) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !active.contains(id), active.count < capacity else { return false }
        active.insert(id); return true
    }
    public func release(_ id: UUID) { lock.lock(); defer { lock.unlock() }; active.remove(id) }
}
