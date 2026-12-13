/// Task handles are actor-owned. Shutdown cancels every operation before
/// waiting for any of them, including a scheduler waiting on another handle.
struct RuntimeTasks: Sendable {
    var regionTask: Task<Void, Error>?
    var maintenance: Task<Void, Never>?
    var updateTask: Task<Void, Never>?
    var speedTest: Task<Void, Never>?
    var subscriptionUpdate: Task<Void, Never>?

    func cancelAndDrain() async {
        let pending = [maintenance, updateTask, speedTest, subscriptionUpdate].compactMap { $0 }
        regionTask?.cancel()
        for task in pending { task.cancel() }
        _ = await regionTask?.result
        for task in pending { await task.value }
    }
}
