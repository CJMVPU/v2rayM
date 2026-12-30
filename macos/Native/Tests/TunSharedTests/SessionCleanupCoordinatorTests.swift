import os
import XCTest
@testable import TunShared

final class SessionCleanupCoordinatorTests: XCTestCase {
    func testDisconnectRetriesUntilCleanupSucceedsAndDeduplicatesByID() {
        let coordinator = SessionCleanupCoordinator(retryDelay: 0.01)
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let finished = expectation(description: "cleanup completed")
        let id = UUID()
        let cleanup: @Sendable () -> Bool = {
            attempts.withLock { count in
                count += 1
                return count >= 3
            }
        }
        coordinator.disconnect(id: id, cleanup: cleanup) { finished.fulfill() }
        // A duplicate disconnect for the same session ID must not launch a second loop.
        coordinator.disconnect(id: id, cleanup: cleanup) { XCTFail("Duplicate completion must not fire") }
        wait(for: [finished], timeout: 1)
        XCTAssertEqual(attempts.withLock { $0 }, 3)
    }

    func testShutdownCoordinatorSucceedsOnceCleanupRecoversBeforeDeadline() {
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let ok = SessionShutdownCoordinator.stop([{
            attempts.withLock { count in
                count += 1
                return count >= 2
            }
        }], timeout: 0.2, retryDelay: 0.01)
        XCTAssertTrue(ok)
        XCTAssertGreaterThanOrEqual(attempts.withLock { $0 }, 2)
    }

    func testShutdownCoordinatorReturnsFalseWhenDeadlineExpires() {
        let ok = SessionShutdownCoordinator.stop([{ false }], timeout: 0.04, retryDelay: 0.01)
        XCTAssertFalse(ok)
    }

    func testSlotLimiterEnforcesCapacityAndReleasesSlot() {
        let limiter = SlotLimiter(capacity: 1)
        let first = UUID(), second = UUID()
        XCTAssertTrue(limiter.acquire(first))
        XCTAssertFalse(limiter.acquire(first))
        XCTAssertFalse(limiter.acquire(second))
        limiter.release(first)
        XCTAssertTrue(limiter.acquire(second))

        let multi = SlotLimiter(capacity: 2)
        XCTAssertTrue(multi.acquire(first))
        XCTAssertFalse(multi.acquire(first))
        XCTAssertTrue(multi.acquire(second))
    }
}
