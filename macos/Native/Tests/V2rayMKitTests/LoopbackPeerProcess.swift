import Darwin
import Foundation
import XCTest

/// Arm the notification before launch so a short-lived child cannot exit
/// between run() and registration. Never enter Foundation's unbounded wait loop.
final class TestChild {
    let process = Process()
    private let exited = DispatchSemaphore(value: 0)

    func run() throws {
        process.terminationHandler = { [exited] _ in exited.signal() }
        try process.run()
    }

    func checkExit(within seconds: Int, file: StaticString = #filePath, line: UInt = #line) {
        let name = process.executableURL?.lastPathComponent ?? "fixture"
        let label = "\(name) pid \(process.processIdentifier)"
        if exited.wait(timeout: .now() + .seconds(seconds)) == .timedOut {
            if process.isRunning { process.terminate() }
            if exited.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 1)
            }
            XCTFail("\(label) exit timed out", file: file, line: line)
        } else {
            XCTAssertEqual(process.terminationStatus, 0, "\(label) failed", file: file, line: line)
        }
    }
}

/// The fixture prints one JSON line on startup and exits on stdin EOF.
/// Bound both sides so a missing line or exit notification cannot stall CI.
final class LoopbackPeerProcess {
    private let child = TestChild()
    private let input = Pipe()
    private let output = Pipe()
    private let mode: String

    init(_ mode: String, arguments: [String] = []) throws {
        self.mode = mode
        let process = child.process
        let script = try XCTUnwrap(Bundle.module.url(forResource: "LoopbackPeer", withExtension: "swift", subdirectory: "Fixtures"))
        process.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        process.arguments = [script.path, mode] + arguments
        process.standardInput = input
        process.standardOutput = output
        try child.run()
    }

    func receive<T: Decodable>(_ type: T.Type, timeout: TimeInterval = 30) throws -> T {
        try JSONDecoder().decode(type, from: readLine(timeout: timeout))
    }

    func runChain() throws -> String {
        try input.fileHandleForWriting.write(contentsOf: Data("run\n".utf8))
        return String(decoding: try readLine(timeout: 15), as: UTF8.self)
    }

    private func readLine(timeout: TimeInterval) throws -> Data {
        let end = ProcessInfo.processInfo.systemUptime + timeout
        var fd = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        var line = Data()
        while line.count < 65536 {
            let remaining = end - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            let ready = poll(&fd, 1, Int32((remaining * 1000).rounded(.up)))
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0, fd.revents & Int16(POLLIN) != 0 else { break }
            let chunk = output.fileHandleForReading.availableData
            guard !chunk.isEmpty else { break }
            line.append(chunk)
            if line.last == 10 { return line }
        }
        throw failure("no complete response within \(timeout)s (\(line.count) bytes)")
    }

    private func failure(_ detail: String) -> NSError {
        NSError(domain: "LoopbackPeer", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "\(mode) peer pid \(child.process.processIdentifier): \(detail)"
        ])
    }

    func stop(file: StaticString = #filePath, line: UInt = #line) {
        try? input.fileHandleForWriting.close()
        defer { try? output.fileHandleForReading.close() }
        child.checkExit(within: 3, file: file, line: line)
    }
}

final class LoopbackPeerTests: XCTestCase {
    func testMissingResponseTimesOutAndPeerStillExits() throws {
        let peer = try LoopbackPeerProcess("geo")
        defer { peer.stop() }
        let port = try peer.receive(Int.self)
        XCTAssertGreaterThan(port, 0)
        XCTAssertThrowsError(try peer.receive(Int.self, timeout: 0.05)) {
            XCTAssertTrue($0.localizedDescription.contains("no complete response"))
        }
    }
}
