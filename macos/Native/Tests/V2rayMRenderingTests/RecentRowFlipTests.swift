import XCTest
import AppKit
import RealityKit
import SwiftUI
@testable import V2rayMKit
@testable import V2rayM

@MainActor final class RecentRowFlipTests: XCTestCase {
    private func face(_ group: Int, _ index: Int = 1) throws -> RecentRowFace {
        RecentRowFace(try XCTUnwrap(RecentConnection.parse(LogEntry(timestamp: "2026-11-17T00:00:00Z", source: "core",
            message: "from tcp:127.0.0.1:1234 accepted tcp:192.0.\(group).\(index):443 [socks >> proxy]", sequence: 1))))
    }
    private func fixture(count: Int = 7, scale: Double = 0.06) throws -> (NSWindow, RecentRowFlipScheduler, [CachedRecentRowView]) {
        AppFont.register()
        let scheduler = RecentRowFlipScheduler(timingScale: scale, seed: 9017)
        let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 260, height: 210), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: window.contentLayoutRect); window.contentView = host
        let rows = try (0..<count).map { index in
            let view = CachedRecentRowView(slot: index, scheduler: scheduler)
            view.frame = CGRect(x: 0, y: index * 28, width: 260, height: 24)
            host.addSubview(view); view.layout()
            view.update(try face(1, index), motion: true, flips: true, reduced: false)
            return view
        }
        window.orderFront(nil)
        return (window, scheduler, rows)
    }
    func testRenderedRowSettlesFaceForwardAfterRelayoutAndSuspension() async throws {
        let (window, _, rows) = try fixture(count: 1)
        let row = rows[0], host = try XCTUnwrap(window.contentView)
        let scene = RealityWindowScene(), stage = RealityStageView(owner: scene)
        stage.frame = host.bounds
        host.addSubview(stage, positioned: .below, relativeTo: row)
        defer { row.stop(); stage.stop(); window.close() }
        let card = UUID()
        scene.update(card, frame: host.bounds, visible: host.bounds, style: .init(shape: .dashboard(.card), depth: 12))
        row.setScene(scene, parent: card)
        let pivot = try XCTUnwrap(scene.root.findEntity(named: "row-pivot"))
        let anchor = try XCTUnwrap(pivot.parent)
        XCTAssertGreaterThan(anchor.position.z, 0.006 + Float(row.bounds.height) / 2000)
        row.update(try face(2), motion: true, flips: true, reduced: false)
        row.startFlip(duration: 0.20)
        try await waitForPresentation {
            scene.synchronizeAnchors()
            return !row.turning && pivot.orientation.angle <= 0.0001
        }
        XCTAssertFalse(row.turning)
        XCTAssertEqual(row.displayed, try face(2))
        XCTAssertEqual(pivot.orientation.angle, 0, accuracy: 0.0001)
        let id = try XCTUnwrap(UUID(uuidString: String(anchor.name.dropFirst("surface-".count))))
        scene.turn(id, degrees: 80, duration: 0)
        XCTAssertGreaterThan(pivot.orientation.angle, 1.0)
        stage.suspend()
        row.freeze()
        XCTAssertEqual(pivot.orientation.angle, 0, accuracy: 0.0001)
        stage.resume()
        XCTAssertEqual(pivot.orientation.angle, 0, accuracy: 0.0001)
    }

    func testUnchangedFacesReuseBitmapAndScheduleNothing() throws {
        let (window, scheduler, rows) = try fixture(count: 1)
        defer { rows.forEach { $0.stop() }; window.close() }
        let before = rows[0].bitmapBuilds
        for _ in 0..<600 { rows[0].update(try face(1, 0), motion: true, flips: true, reduced: false) }
        XCTAssertEqual(rows[0].bitmapBuilds, before)
        XCTAssertEqual(scheduler.activeCount, 0); XCTAssertEqual(scheduler.pendingCount, 0)
    }
    func testNextFaceIsPreparedHiddenWithoutChangingVisibleContent() throws {
        let (window, scheduler, rows) = try fixture(count: 1)
        defer { rows.forEach { $0.stop() }; window.close() }
        rows[0].update(try face(2), motion: true, flips: true, reduced: false)
        rows[0].startFlip(duration: 1)
        XCTAssertEqual(rows[0].displayed, try face(1, 0))
        XCTAssertTrue(rows[0].turning)
        XCTAssertEqual(rows[0].preparedFace, try face(2), "The next face must be prepared without replacing displayed content")
        XCTAssertGreaterThanOrEqual(rows[0].bitmapBuilds, 2)
        XCTAssertLessThanOrEqual(scheduler.activeCount, 2)
    }
    func testConnectionMovingBetweenSlotsReusesSharedFace() throws {
        let (window, scheduler, rows) = try fixture(count: 2)
        defer { rows.forEach { $0.stop() }; window.close() }
        let builds = rows.map(\.bitmapBuilds).reduce(0, +)
        rows[0].update(try face(8), motion: true, flips: false, reduced: true)
        rows[1].update(try face(8), motion: true, flips: false, reduced: true)
        XCTAssertEqual(rows.map(\.bitmapBuilds).reduce(0, +) - builds, 1)
        XCTAssertEqual(scheduler.activeCount, 0)
    }
    func testTwoTurnBudgetIndependentOrderAndLatestWins() async throws {
        let (window, scheduler, rows) = try fixture()
        defer { rows.forEach { $0.stop() }; window.close() }
        var starts: [Int] = []; scheduler.onStart = { starts.append($0) }
        for row in rows { row.update(try face(2, row.slot), motion: true, flips: true, reduced: false) }
        try await Task.sleep(for: .milliseconds(45))
        for group in 3...20 {
            for row in rows { row.update(try face(group, row.slot), motion: true, flips: true, reduced: false) }
        }
        try await waitForPresentation {
            scheduler.activeCount == 0 && scheduler.pendingCount == 0 && rows.allSatisfy { !$0.turning }
        }
        XCTAssertLessThanOrEqual(scheduler.peakConcurrent, 2)
        XCTAssertGreaterThan(starts.count, 0)
        XCTAssertNotEqual(starts, Array(0..<7), "Do not use slot order as a wave")
        XCTAssertEqual(Set(starts).count, 7)
        XCTAssertLessThanOrEqual(starts.count, 10, "Intermediate values must not queue turns")
        for row in rows {
            XCTAssertEqual(row.displayed, try face(20, row.slot))
            XCTAssertLessThanOrEqual(row.bitmapBuilds, 4, "Do not rasterize every pending update")
        }
        XCTAssertEqual(scheduler.activeCount, 0); XCTAssertEqual(scheduler.pendingCount, 0)
    }
    func testFreezeCancelsTurnsAndLateUpdatesThenThawsToLatest() async throws {
        let (window, scheduler, rows) = try fixture(scale: 0.2)
        defer { rows.forEach { $0.stop() }; window.close() }
        for row in rows { row.update(try face(2, row.slot), motion: true, flips: true, reduced: false) }
        try await Task.sleep(for: .milliseconds(130))
        NotificationCenter.default.post(name: .dashboardWillFreeze, object: window)
        let builds = rows.map(\.bitmapBuilds)
        for row in rows { row.update(try face(9, row.slot), motion: true, flips: true, reduced: false) }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(scheduler.activeCount, 0); XCTAssertEqual(scheduler.pendingCount, 0)
        XCTAssertEqual(rows.map(\.bitmapBuilds), builds)
        XCTAssertTrue(rows.allSatisfy { $0.frozen && !$0.turning })
        var starts = 0; scheduler.onStart = { _ in starts += 1 }
        NotificationCenter.default.post(name: .dashboardDidThaw, object: window)
        for row in rows { row.update(try face(9, row.slot), motion: true, flips: false, reduced: false) }
        try await waitForPresentation { rows.allSatisfy { !$0.recovering } }
        for row in rows { XCTAssertEqual(row.displayed, try face(9, row.slot)); XCTAssertFalse(row.recovering) }
        XCTAssertEqual(starts, 0, "Restoration must not replay queued flips")
    }
    func testReduceMotionAndDismantleCancelPendingTurns() async throws {
        let (window, scheduler, rows) = try fixture()
        defer { rows.forEach { $0.stop() }; window.close() }
        for row in rows {
            row.update(try face(2, row.slot), motion: true, flips: true, reduced: false)
            row.update(try face(3, row.slot), motion: true, flips: true, reduced: true)
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(scheduler.peakConcurrent, 0)
        for row in rows { XCTAssertEqual(row.displayed, try face(3, row.slot)) }
        for row in rows { row.update(try face(4, row.slot), motion: true, flips: true, reduced: false); row.stop() }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(scheduler.activeCount, 0); XCTAssertEqual(scheduler.pendingCount, 0)
    }

    func testEmptyPlaceholderWellFlipsIntoConnectionAndCardMountsSevenFixedSlots() async throws {
        let (window, _, rows) = try fixture(count: 1, scale: 0.05)
        defer { rows.forEach { $0.stop() }; window.close() }
        let row = rows[0]
        row.update(.empty, motion: true, flips: false, reduced: true)
        XCTAssertEqual(row.displayed, .empty)
        row.update(try face(7, 1), motion: true, flips: true, reduced: false)
        row.startFlip(duration: 0.06)
        try await waitForPresentation { !row.turning }
        XCTAssertEqual(row.displayed, try face(7, 1))

        let one = [try XCTUnwrap(RecentConnection.parse(LogEntry(timestamp: "2026-11-17T00:00:00Z", source: "core",
            message: "from tcp:127.0.0.1:1234 accepted tcp:192.0.2.1:443 [socks >> proxy]", sequence: 1)))]
        let cardSize = CGSize(width: 280, height: 205)
        let container = NSView(frame: CGRect(origin: .zero, size: cardSize))
        let scene = RealityWindowScene()
        let stage = RealityStageView(owner: scene)
        stage.frame = container.bounds
        container.addSubview(stage)
        let host = NSHostingView(rootView: RecentConnectionsCard(connections: one, coreRunning: true, dataReady: true)
            .frame(width: cardSize.width, height: cardSize.height)
            .environment(\.dashboardVisibilityOverride, true))
        host.frame = container.bounds
        container.addSubview(host)
        let cardWindow = NSWindow(contentRect: container.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        cardWindow.isReleasedWhenClosed = false
        cardWindow.contentView = container
        cardWindow.orderFront(nil)
        defer { stage.stop(); cardWindow.close() }
        host.layoutSubtreeIfNeeded()
        func allRows(_ view: NSView) -> [CachedRecentRowView] {
            (view as? CachedRecentRowView).map { [$0] } ?? view.subviews.flatMap(allRows)
        }
        let mounted = allRows(host)
        XCTAssertEqual(mounted.count, 7, "RecentConnectionsCard must mount all 7 fixed slots even with 1 connection")
        XCTAssertEqual(mounted.filter { $0.displayed?.isEmpty == false }.count, 1)
        XCTAssertEqual(mounted.filter { $0.displayed == .empty }.count, 6)

        // Verify RealityKit 3D row placement has identical margins on all four sides and exact rowSpacing.
        let cardID = UUID()
        scene.update(cardID, frame: container.bounds, visible: container.bounds,
                     style: .init(shape: .dashboard(.card), depth: 12))
        let sorted = mounted.sorted { $0.slot < $1.slot }
        for row in sorted {
            let offset = CGFloat(row.slot) - CGFloat(RecentConnectionsCard.maxVisibleRows - 1) / 2
            row.setScene(scene, parent: cardID, offset: offset, spacing: RecentConnectionsCard.rowSpacing)
        }
        scene.synchronizeAnchors()
        let rowFrames = scene.items.values
            .filter { $0.style.parentID == cardID && $0.style.rowOffset != nil }
            .sorted { ($0.style.rowOffset ?? 0) < ($1.style.rowOffset ?? 0) }
            .map(\.frame)
        XCTAssertEqual(rowFrames.count, 7)
        let leftMargin = cardSize.width / 2 + rowFrames[0].minX
        let rightMargin = cardSize.width / 2 - rowFrames[0].maxX
        let topMargin = cardSize.height / 2 + rowFrames[0].minY
        let bottomMargin = cardSize.height / 2 - rowFrames[6].maxY
        XCTAssertGreaterThanOrEqual(topMargin, RecentConnectionsCard.cardPadding - 0.01)
        XCTAssertEqual(leftMargin, topMargin, accuracy: 0.01)
        XCTAssertEqual(rightMargin, topMargin, accuracy: 0.01)
        XCTAssertEqual(bottomMargin, topMargin, accuracy: 0.01)
        for index in 1..<rowFrames.count {
            XCTAssertEqual(rowFrames[index].height, rowFrames[0].height, accuracy: 0.01)
            XCTAssertEqual(rowFrames[index].minY - rowFrames[index - 1].maxY, RecentConnectionsCard.rowSpacing, accuracy: 0.01)
        }
    }
}
