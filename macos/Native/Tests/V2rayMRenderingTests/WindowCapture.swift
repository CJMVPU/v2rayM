import Foundation
import XCTest

/// WindowServer can stop responding on an unattended runner. Bound both
/// execution and shutdown, and never read a partial image after an error.
func runWindowCapture(_ process: Process, timeout: TimeInterval = 10) throws {
    let attempts = process.executableURL?.path == "/usr/sbin/screencapture" ? 3 : 1
    var current = process
    for attempt in 1...attempts {
        do {
            try runBoundedProcess(current, timeout: timeout)
            return
        } catch CaptureFailure.failed where attempt < attempts {
            // WindowServer/ScreenCaptureKit occasionally rejects a freshly ordered window
            // on the first attempt with a transient deinit transition.
            Thread.sleep(forTimeInterval: 0.15)
            let retry = Process()
            retry.executableURL = current.executableURL
            retry.arguments = current.arguments
            retry.environment = current.environment
            retry.currentDirectoryURL = current.currentDirectoryURL
            current = retry
        }
    }
}

private func runBoundedProcess(_ process: Process, timeout: TimeInterval) throws {
    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in finished.signal() }
    try process.run()
    guard finished.wait(timeout: .now() + timeout) == .success else {
        if process.isRunning { process.terminate() }
        if finished.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        throw CaptureFailure.timedOut
    }
    guard process.terminationStatus == 0 else { throw CaptureFailure.failed(process.terminationStatus) }
}

private enum CaptureFailure: Error, Equatable {
    case timedOut
    case failed(Int32)
}

final class WindowCaptureTests: XCTestCase {
    func testCaptureChecksExitStatusAndBoundsWaiting() throws {
        func fixture(_ name: String, _ args: [String] = []) -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/" + name)
            p.arguments = args
            return p
        }
        try runWindowCapture(fixture("true"))
        XCTAssertThrowsError(try runWindowCapture(fixture("false"))) {
            XCTAssertEqual($0 as? CaptureFailure, .failed(1))
        }
        let stalled = Process()
        stalled.executableURL = URL(fileURLWithPath: "/bin/sleep")
        stalled.arguments = ["30"]
        XCTAssertThrowsError(try runWindowCapture(stalled, timeout: 0.1)) {
            XCTAssertEqual($0 as? CaptureFailure, .timedOut)
        }
        XCTAssertFalse(stalled.isRunning)
    }
}
