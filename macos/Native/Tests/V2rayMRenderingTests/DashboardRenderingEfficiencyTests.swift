import XCTest
import AppKit
import SwiftUI
import Combine
@testable import V2rayM

@MainActor private final class EfficiencyFixture: ObservableObject {
    @Published var angle = 0.0
    @Published var motion = true
    var fronts = 0
    var backs = 0
}
private struct SurfaceFixture: View {
    @ObservedObject var state: EfficiencyFixture
    var body: some View {
        DashboardSolidSurface(angle: state.angle, kind: .card, animates: state.motion,
            front: Text("front").frame(width: 200, height: 100)
                .onAppear { state.fronts += 1 },
            back: Text("back").frame(width: 200, height: 100)
                .onAppear { state.backs += 1 })
    }
}
final class DashboardRenderingEfficiencyTests: XCTestCase {
    @MainActor func testFreezingRetiresInFlightSurfaceGeometryWithoutReplacingFront() async throws {
        let state = EfficiencyFixture()
        let host = NSHostingView(rootView: SurfaceFixture(state: state))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(80))
        withAnimation(.linear(duration: 1.5)) { state.angle = 150 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(state.backs, 0)
        // Leave the animation's target in place: freezing must gate SwiftUI's
        // already-created interpolator, not depend on a worker resetting it.
        state.motion = false
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(state.backs, 0, "The old animation must not build its back while frozen")
        XCTAssertEqual(state.fronts, 1, "The existing front tree must remain mounted")
        state.angle = 0; state.motion = true
        try await Task.sleep(for: .milliseconds(50))
        withAnimation(.linear(duration: 0.1)) { state.angle = 150 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(state.backs, 1, "Foreground solid flips must still render their back")
        XCTAssertEqual(state.fronts, 1)
    }

    @MainActor func testReattachedWindowReconcilesWakeAndSessionReturnMissedWhileDetached() async throws {
        var latest: DashboardVisibilityState?
        let watcher = DashboardVisibilityObserver.Watcher(changed: { latest = $0 }, querySession: { (false, true) }, displayAsleep: { _ in false })
        let window = NSWindow(contentRect: NSRect(x: 20, y: 20, width: 120, height: 100),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = watcher
        window.orderFront(nil)
        let events = NSWorkspace.shared.notificationCenter
        events.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        events.post(name: NSWorkspace.sessionDidResignActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(latest?.sleeping, true)
        XCTAssertEqual(latest?.sessionActive, false)
        window.contentView = NSView()
        XCTAssertNil(watcher.window)
        events.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        events.post(name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil)
        window.contentView = watcher
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(latest?.sleeping, false, "The detached window missed wake")
        XCTAssertEqual(latest?.sessionActive, true, "The detached window missed session reactivation")
    }

    @MainActor func testDepartureBurstUsesCachedLockStateAndKeepsFreezing() {
        var queries = 0, freezes = 0
        var locked = true
        var latest: DashboardVisibilityState?
        let view = DashboardVisibilityObserver.Watcher(changed: { latest = $0 }, querySession: {
            queries += 1; return (locked, true)
        })
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let observer = NotificationCenter.default.addObserver(forName: .dashboardWillFreeze, object: window, queue: .main) { _ in freezes += 1 }
        window.contentView = view
        defer { NotificationCenter.default.removeObserver(observer); view.stop(); window.close() }
        XCTAssertEqual(queries, 1)
        for _ in 0..<20 {
            NotificationCenter.default.post(name: NSApplication.willResignActiveNotification, object: NSApp)
            NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: window)
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        XCTAssertEqual(queries, 1, "Departure must not synchronously query session state before freezing")
        XCTAssertGreaterThan(freezes, 0, "Geometry/occlusion bursts must keep newly attached clocks frozen")
        XCTAssertEqual(latest?.locked, true, "Cached lock state must remain authoritative during departure")
        locked = false
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        XCTAssertEqual(queries, 2, "Return must reconcile the lock state, even if an unlock notification was missed")
        XCTAssertEqual(latest?.locked, false)
    }

    @MainActor func testGeometryBurstsDoNotRepublishSuspendedOrReturningPhase() async throws {
        let coordinator = DashboardVisibilityCoordinator(returnDelay: 0.04, catchUpDuration: 0.02)
        var state = DashboardVisibilityState(windowVisible: true, occluded: false)
        coordinator.update(state)
        var publications = 0
        let observation = coordinator.objectWillChange.sink { publications += 1 }
        defer { observation.cancel(); coordinator.stop() }
        state.appActive = false; coordinator.update(state)
        for _ in 0..<20 { state.surfaceRevision += 1; coordinator.update(state) }
        XCTAssertEqual(publications, 1)
        state.appActive = true; coordinator.update(state)
        for _ in 0..<20 { state.surfaceRevision += 1; coordinator.update(state) }
        XCTAssertEqual(publications, 2, "Return geometry must restart the quiet timer without republishing identical state")
        try await waitForPresentation { coordinator.phase == .live }
        XCTAssertEqual(coordinator.phase, .live)
        XCTAssertEqual(publications, 4, "Only suspended, returning, catchingUp and live should publish")
    }

    func testEveryVisibilityBlockerSuspendsRendering() {
        let visible = DashboardVisibilityState(windowVisible: true, occluded: false)
        XCTAssertTrue(visible.permitsRendering)
        for key in [\DashboardVisibilityState.minimized, \.minimizing, \.preparingToMinimize, \.occluded, \.appHidden, \.locked, \.sleeping] {
            var blocked = visible; blocked[keyPath: key] = true
            XCTAssertFalse(blocked.permitsRendering)
        }
        var blocked = visible; blocked.windowVisible = false; XCTAssertFalse(blocked.permitsRendering)
        blocked = visible; blocked.sessionActive = false; XCTAssertFalse(blocked.permitsRendering)
        blocked = visible; blocked.locked = true; blocked.sleeping = false
        XCTAssertFalse(blocked.permitsRendering, "Display wake must not override a still-locked session")
    }

    @MainActor func testEarlyMinimizeNotificationIsSynchronousAndLatchedUntilRestore() {
        var values: [DashboardVisibilityState] = []
        let view = DashboardVisibilityObserver.Watcher { values.append($0) }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = view
        defer { view.stop(); window.close() }
        NotificationCenter.default.post(name: NSWindow.willMiniaturizeNotification, object: window)
        XCTAssertEqual(values.last?.minimizing, true, "Will event must freeze synchronously, before isMiniaturized changes")
        XCTAssertFalse(window.isMiniaturized)
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
        XCTAssertEqual(values.last?.minimizing, true, "Intermediate visibility events must not thaw the window")
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        XCTAssertEqual(values.last?.minimizing, false)
    }

    @MainActor func testDisplayClockCannotReattachBetweenEarlyFreezeAndSwiftUIUpdate() {
        let clock = DashboardDisplayClock()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { clock.stop(); window.close() }
        clock.attach(window: window, enabled: true)
        XCTAssertTrue(clock.isRunning)
        clock.freeze()
        XCTAssertFalse(clock.isRunning)
        clock.attach(window: window, enabled: true)
        XCTAssertFalse(clock.isRunning, "A stale enabled body must not restart the display link")
        clock.attach(window: window, enabled: false)
        clock.freeze() // An extra occlusion notification can arrive after the disabled body.
        clock.attach(window: window, enabled: true)
        XCTAssertFalse(clock.isRunning)
        clock.thaw()
        clock.attach(window: window, enabled: true)
        XCTAssertTrue(clock.isRunning)
        clock.attach(window: nil, enabled: true)
        XCTAssertFalse(clock.isRunning, "Detaching a window must invalidate its display link")
    }

    @MainActor func testRequests120AndAdaptsToScreenCapabilities() {
        for (maximum, expected) in [(120, 120), (144, 120), (60, 60), (48, 48)] {
            let range = DashboardDisplayClock.range(maximum: maximum)
            XCTAssertEqual(range.preferred, Float(expected))
            XCTAssertEqual(range.maximum, Float(expected))
            XCTAssertLessThanOrEqual(range.minimum, range.maximum)
        }
    }

    @MainActor func testFrontExistsOnceAndBackOnlyWhileFacingViewer() async throws {
        let state = EfficiencyFixture()
        let host = NSHostingView(rootView: SurfaceFixture(state: state))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host; window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.fronts, 1, "Layout must not instantiate a second hidden front subtree")
        XCTAssertEqual(state.backs, 0, "Resting surfaces must not mount the back")
        state.angle = 150
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.fronts, 1, "The front's state must survive turning")
        XCTAssertEqual(state.backs, 1)
        state.angle = 0
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(state.fronts, 1)
    }

    @MainActor func testEarlyFreezeAndQuickReturnCancelStaleResume() async throws {
        let coordinator = DashboardVisibilityCoordinator(returnDelay: 0.05, catchUpDuration: 0.04)
        let visible = DashboardVisibilityState(windowVisible: true, occluded: false)
        var occluded = visible; occluded.occluded = true
        coordinator.update(visible)
        XCTAssertEqual(coordinator.phase, .live)
        coordinator.update(occluded)
        XCTAssertEqual(coordinator.phase, .suspended)
        XCTAssertFalse(coordinator.phase.rendersMotion)
        XCTAssertFalse(coordinator.phase.acceptsData)
        try await Task.sleep(for: .milliseconds(30))
        let sawCatchingUp = expectation(description: "Dashboard entered catch-up phase")
        let reachedLive = expectation(description: "Dashboard returned to live phase")
        coordinator.phaseChanged = { phase in
            if phase == .catchingUp {
                XCTAssertFalse(phase.permitsFlips)
                sawCatchingUp.fulfill()
            } else if phase == .live {
                reachedLive.fulfill()
            }
        }
        coordinator.update(visible)
        XCTAssertEqual(coordinator.phase, .returning)
        await fulfillment(of: [sawCatchingUp, reachedLive], timeout: 2, enforceOrder: true)
        XCTAssertEqual(coordinator.phase, .live, "Cancelled departure must not suspend a restored window")
        coordinator.phaseChanged = nil
        coordinator.update(occluded)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(coordinator.phase, .suspended)
        coordinator.stop()
    }

    @MainActor func testStageManagerThumbnailCanRemainVisibleWhileInactive() async throws {
        let coordinator = DashboardVisibilityCoordinator(returnDelay: 0.02, catchUpDuration: 0.02)
        var state = DashboardVisibilityState(windowVisible: true, occluded: false)
        coordinator.update(state)
        state.appActive = false; coordinator.update(state)
        XCTAssertEqual(coordinator.phase, .suspended)
        XCTAssertFalse(state.permitsRendering)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(coordinator.phase, .suspended)
        let resumed = expectation(description: "Dashboard finished catching up")
        coordinator.phaseChanged = { if $0 == .live { resumed.fulfill() } }
        state.appActive = true; coordinator.update(state)
        XCTAssertEqual(coordinator.phase, .returning)
        await fulfillment(of: [resumed], timeout: 2)
        XCTAssertEqual(coordinator.phase, .live)
        coordinator.stop()
    }

    @MainActor func testStageResumeRunsBeforeDashboardCatchUpPublication() async throws {
        let coordinator = DashboardVisibilityCoordinator(returnDelay: 0.02, catchUpDuration: 0.02)
        var state = DashboardVisibilityState(windowVisible: true, occluded: false)
        coordinator.update(state)
        state.appActive = false; coordinator.update(state)
        var order: [String] = []
        let done = expectation(description: "Returned to live")
        coordinator.stagePhaseChanged = { phase in
            if phase == .catchingUp { order.append("stage") }
        }
        coordinator.phaseChanged = { phase in
            if phase == .catchingUp { order.append("dashboard") }
            if phase == .live { done.fulfill() }
        }
        state.appActive = true; coordinator.update(state)
        await fulfillment(of: [done], timeout: 2)
        XCTAssertEqual(order, ["stage", "dashboard"], "Stage must thaw before catch-up ring fractions publish")
        coordinator.stop()
    }

    @MainActor func testWillMiniaturizeFreezesBeforeMinimizedFlagAndGeometryDefersReturn() async throws {
        let coordinator = DashboardVisibilityCoordinator(returnDelay: 0.06, catchUpDuration: 0.02)
        var state = DashboardVisibilityState(windowVisible: true, occluded: false)
        coordinator.update(state)
        state.minimizing = true; coordinator.update(state)
        XCTAssertFalse(state.minimized)
        XCTAssertEqual(coordinator.phase, .suspended)
        state.minimizing = false; coordinator.update(state)
        XCTAssertEqual(coordinator.phase, .returning)
        try await Task.sleep(for: .milliseconds(40))
        state.surfaceRevision += 1; coordinator.update(state)
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(coordinator.phase, .returning, "A moving/restoring surface must remain frozen")
        try await waitForPresentation { coordinator.phase == .live }
        XCTAssertEqual(coordinator.phase, .live)
        coordinator.stop()
    }

    @MainActor func testHardBlockersCancelGraceAndCannotBeOverriddenByLateTasks() async throws {
        for key in [\DashboardVisibilityState.minimized, \.appHidden, \.locked, \.sleeping] {
            let coordinator = DashboardVisibilityCoordinator(returnDelay: 0.04, catchUpDuration: 0.02)
            var state = DashboardVisibilityState(windowVisible: true, occluded: false)
            coordinator.update(state); state.occluded = true; coordinator.update(state)
            state.occluded = false; coordinator.update(state)
            state[keyPath: key] = true; coordinator.update(state)
            XCTAssertEqual(coordinator.phase, .suspended)
            try await Task.sleep(for: .milliseconds(90))
            XCTAssertEqual(coordinator.phase, .suspended)
            coordinator.stop()
        }
    }

    @MainActor func testFrozenPresentationIgnoresBackgroundUpdatesAndReadsLatestOnResume() async throws {
        let model = AppModel()
        let source = DashboardPresentationSource(model: model)
        source.setEnabled(true)
        model.connecting = true
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(source.snapshot.connecting)
        source.setEnabled(false)
        let frozenDate = source.snapshot.now
        for _ in 0..<100 { model.connecting.toggle() }
        model.connecting = false
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertEqual(source.snapshot.now, frozenDate)
        XCTAssertTrue(source.snapshot.connecting)
        source.setEnabled(true)
        XCTAssertFalse(source.snapshot.connecting)
        XCTAssertGreaterThan(source.snapshot.now, frozenDate)
        source.setEnabled(false)
    }

    @MainActor func testWindowResourceCacheEvictsLeastRecentlyUsedEntry() {
        let cache = WindowResourceCache<String, Int>(limit: 2)
        var builds = 0
        _ = cache.value(for: "a") { builds += 1; return 1 }
        _ = cache.value(for: "b") { builds += 1; return 2 }
        // Promote "a" so "b" becomes the least recently used entry.
        XCTAssertEqual(cache.value(for: "a") { builds += 1; return 99 }, 1)
        _ = cache.value(for: "c") { builds += 1; return 3 }
        XCTAssertEqual(builds, 3)
        XCTAssertNotNil(cache.values["a"])
        XCTAssertNil(cache.values["b"])
        XCTAssertNotNil(cache.values["c"])
    }
}
