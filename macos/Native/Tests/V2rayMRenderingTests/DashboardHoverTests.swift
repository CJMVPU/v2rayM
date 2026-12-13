import AppKit
import RealityKit
import SwiftUI
import XCTest
@testable import V2rayM
@testable import V2rayMKit

@MainActor final class DashboardHoverTests: XCTestCase {
    func testPointerKeepsAllSolidsAndHitTargetsStationary() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AppModel(dataDirectory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let now = Date(), stamp = ISO8601DateFormatter().string(from: now)
        model.ready = true
        model.lastStatusRefresh = now
        let status = try JSONDecoder().decode(RuntimeStatus.self, from: JSONSerialization.data(withJSONObject:
            ["coreRunning": true, "xrayAvailable": true, "runningProfileId": "fixture", "runtimeState": "running",
             "coreStartedAt": ISO8601DateFormatter().string(from: now.addingTimeInterval(-360)), "trafficEnabled": true,
             "traffic": ["proxyUp": 100, "proxyDown": 200, "directUp": 300, "directDown": 400, "sampleSeconds": 1, "sampledAt": stamp]]))
        model.status = status
        model.telemetry.record(status, now: now)
        let logs = ["proxy", "direct"].enumerated().map { i, route in
            LogEntry(timestamp: stamp, source: "core", message: "from test accepted tcp:192.0.2.\(i + 1):443 [socks >> \(route)]", sequence: Int64(i))
        }
        model.dashboard.update(state: status, recent: RecentConnection.recent(logs, previous: [], since: .distantPast))
        let host = NSHostingView(rootView: ContentView().environmentObject(model)
            .environment(\.dashboardVisibilityOverride, true).environment(\.presentsInitialDashboard, true).preferredColorScheme(.dark)
            .background(WindowTracker { _ in }))
        let window = NSWindow(contentRect: NSRect(x: 140, y: 150, width: 860, height: 600),
            styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        window.orderFrontRegardless()
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        func anchors() -> [RealitySurfaceAnchor] { all(host).compactMap { $0 as? RealitySurfaceAnchor } }
        func findTarget(_ page: Page) -> NavigationButton.Button? {
            all(host).compactMap { $0 as? NavigationButton.Button }.first { $0.identifier?.rawValue == page.rawValue }
        }
        func target(_ page: Page) throws -> NavigationButton.Button { try XCTUnwrap(findTarget(page)) }
        let limit = ContinuousClock.now + .seconds(3)
        while (window.alphaValue == 0 || anchors().filter { $0.style.rowOffset != nil && $0.textureImage != nil }.count != 2 ||
               findTarget(.profiles) == nil) && ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(20)) }
        let face = try XCTUnwrap(all(host).compactMap { $0 as? PageFaceView }.first)
        let rows = anchors().filter { $0.style.rowOffset != nil && $0.textureImage != nil }
        XCTAssertEqual(rows.count, 2)
        let rowImages = rows.map(\.textureImage)
        let solids = anchors().filter { $0.style.shape == .dashboard(.dial) || $0.style.shape == .dashboard(.card) }
        XCTAssertEqual(solids.count, 4)
        XCTAssertFalse(all(face).contains { $0 is NavigationButton.Button })
        for anchor in solids {
            let original = anchor.convert(anchor.bounds, to: nil)
            // Include the old node-name hotspot in the lower half of the status card.
            for ratio in [0.5, 0.35] {
                let point = NSPoint(x: original.midX, y: original.minY + original.height * ratio)
                let hit = host.hitTest(host.superview!.convert(point, from: nil))
                XCTAssertFalse(hit is NavigationButton.Button)
                for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
                    let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
                    window.sendEvent(event)
                }
            }
            try await Task.sleep(for: .milliseconds(120))
            XCTAssertEqual(face.page, .home)
            XCTAssertFalse(face.subviews.contains { $0 is PageCubeOverlay })
            XCTAssertEqual(anchor.convert(anchor.bounds, to: nil), original)
            XCTAssertEqual(anchor.style.faceScale, 1, accuracy: 0.002)
            XCTAssertEqual(anchor.style.angle, 0, accuracy: 0.1)
            XCTAssertEqual(anchor.style.tilt, 0, accuracy: 0.1)
            XCTAssertFalse(anchor.style.highlighted)
            XCTAssertTrue(rows.indices.allSatisfy { rows[$0].textureImage === rowImages[$0] })
        }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let settings = try target(.settings)
        let dial = try XCTUnwrap(anchors().first { $0.style.shape == .dashboard(.dial) })
        XCTAssertEqual(dial.style.faceScale, 1, accuracy: 0.002)
        settings.sendAction(settings.action, to: settings.target)
        let turnDeadline = ContinuousClock.now + .seconds(3)
        while face.page == .home && ContinuousClock.now < turnDeadline {
            let cover = face.subviews.compactMap { $0 as? PageCubeOverlay }.first
            if let cover {
                XCTAssertNotNil(cover.layer?.sublayers?.first?.sublayers?.first?.contents)
            } else {
                XCTAssertEqual(dial.style.faceScale, 1, accuracy: 0.002, "The live disc must remain stationary until covered")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(face.page, .settings)
        while face.subviews.contains(where: { $0 is PageCubeOverlay }) && ContinuousClock.now < turnDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(face.subviews.contains { $0 is PageCubeOverlay })
    }
}
