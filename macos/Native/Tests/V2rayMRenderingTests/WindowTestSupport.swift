import AppKit
import XCTest

/// AppKit may synchronously track the mouse inside mouseDown. Queue the release
/// first so a tracking control never has to wait for the test to regain control.
@MainActor func clickWindow(_ window: NSWindow, at location: NSPoint, moveFirst: Bool = false) throws {
    let eventNumber = Int.random(in: 10000...30000)
    func event(_ type: NSEvent.EventType) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(with: type, location: location, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: eventNumber, clickCount: 1, pressure: 1))
    }
    if moveFirst { window.sendEvent(try event(.mouseMoved)) }
    let down = try event(.leftMouseDown)
    let up = try event(.leftMouseUp)
    NSApp.postEvent(up, atStart: true)
    window.sendEvent(down)
    // SwiftUI may return immediately. Dispatch only our own unconsumed release.
    let queued = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: false)
    // AppKit may return a copy of the event.
    if let queued, queued.windowNumber == up.windowNumber, queued.eventNumber == eventNumber,
       queued.locationInWindow == up.locationInWindow {
        _ = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true)
        window.sendEvent(up)
    }
}

@MainActor func waitForPresentation(_ ready: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
    let deadline = ContinuousClock.now + .seconds(2)
    while !ready() {
        guard ContinuousClock.now < deadline else {
            XCTFail("Presentation did not reach its expected state within 2 seconds", file: file, line: line)
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

@MainActor final class WindowClickTests: XCTestCase {
    private final class TrackingView: NSView {
        var releases = 0
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {
            let up = window?.nextEvent(matching: .leftMouseUp, until: Date(timeIntervalSinceNow: 0.5),
                                       inMode: .eventTracking, dequeue: true)
            XCTAssertEqual(up?.eventNumber, event.eventNumber)
            if let up { mouseUp(with: up) }
        }
        override func mouseUp(with event: NSEvent) { releases += 1 }
    }

    func testTrackingLoopReceivesExactlyOneRelease() async throws {
        let view = TrackingView(frame: NSRect(x: 0, y: 0, width: 100, height: 60))
        let window = NSWindow(contentRect: view.bounds, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        await Task.yield()
        try clickWindow(window, at: NSPoint(x: 50, y: 30))
        XCTAssertEqual(view.releases, 1)
    }
}
