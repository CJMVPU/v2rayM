import Foundation
import XCTest
import V2rayMApplication
import V2rayMDomain
@testable import V2rayMKit

final class SubscriptionPolicyTests: XCTestCase {
    func testProxyFailureRequiresExplicitOptInForDirectRetry() async throws {
        let proxy = ProxyEndpoints(loopbackPort: 1234)
        var calls: [ProxyEndpoints?] = []
        func receive(_ target: ProxyEndpoints?) async throws -> String {
            calls.append(target)
            if target != nil { throw URLError(.cannotConnectToHost) }
            return "direct"
        }
        do {
            _ = try await SubscriptionTransfer.load(route: .proxyRequired, endpoints: proxy, fetch: receive)
            XCTFail("unexpected fallback")
        } catch is URLError {}
        XCTAssertEqual(calls, [proxy])
        XCTAssertThrowsError(try SubscriptionRoute.proxyRequired.attempts(endpoints: nil))
        let result = try await SubscriptionTransfer.load(route: .proxyWithDirectRetry, endpoints: proxy, fetch: receive)
        XCTAssertEqual(result, "direct")
        XCTAssertEqual(calls, [proxy, proxy, nil])
        XCTAssertEqual(try SubscriptionRoute.direct.attempts(endpoints: proxy), [nil])
    }

    func testNodeAndDecodedSizeLimits() throws {
        let link = "socks://127.0.0.1:1080"
        let text = link + "\n" + link
        let encoded = Data(text.utf8).base64EncodedString()
        XCTAssertThrowsError(try ShareLinkImport.decode(encoded, maximumNodes: 1)) { XCTAssertTrue($0 is SubscriptionLimit) }
        XCTAssertThrowsError(try ShareLinkImport.decode(encoded, maximumBytes: 10)) { XCTAssertTrue($0 is SubscriptionLimit) }
        var budget = SubscriptionBudget(bytes: 200, nodes: 3)
        try budget.consume(bytes: 100, nodes: 2)
        XCTAssertThrowsError(try budget.consume(bytes: 101, nodes: 1))
        XCTAssertThrowsError(try budget.consume(bytes: 10, nodes: 2))
    }

    func testHeaderAndStreamingLimits() async throws {
        let script = try XCTUnwrap(Bundle.module.url(forResource: "LoopbackPeer", withExtension: "swift", subdirectory: "Fixtures"))
        let peer = Process(), input = Pipe(), output = Pipe()
        peer.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        peer.arguments = [script.path, "geo"]
        peer.standardInput = input
        peer.standardOutput = output
        try peer.run()
        defer { try? input.fileHandleForWriting.close(); peer.waitUntilExit() }
        let port = try XCTUnwrap(Int(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)))
        for scenario in ["oversized", "unbounded"] {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/\(scenario)/sample"))
            do {
                _ = try await SubscriptionDownload.download(URLRequest(url: url), proxyEndpoints: nil, maximumBytes: 128)
                XCTFail("accepted oversize data")
            } catch SubscriptionLimit.bytes {}
        }
    }
}
