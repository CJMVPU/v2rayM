import XCTest
@testable import V2rayMKit

final class RecentConnectionTests: XCTestCase {
    private func log(_ message: String) -> LogEntry {
        LogEntry(timestamp: "2026-10-22T12:00:00Z", source: "core", message: message, sequence: 1)
    }
    func testAccessEventsIPv6AndRouting() {
        let domain = RecentConnection.parse(log("from tcp:127.0.0.1:1234 accepted tcp:example.com:443 [socks >> proxy]"))
        XCTAssertEqual(domain?.host, "example.com"); XCTAssertEqual(domain?.routeTitle, "代理")
        let v6 = RecentConnection.parse(log("from udp:[::1]:1234 accepted udp:[2606:4700::1111]:443 [tun -> direct]"))
        XCTAssertEqual(v6?.host, "2606:4700::1111"); XCTAssertEqual(v6?.port, 443); XCTAssertEqual(v6?.route, "direct"); XCTAssertEqual(v6?.routeTitle, "直连")
        XCTAssertNil(RecentConnection.parse(log("failed to connect to example.com:443")))
        XCTAssertNil(RecentConnection.parse(log("accepted tcp:example.com:443 [proxy]")))
        XCTAssertNil(RecentConnection.parse(log("from udp:127.0.0.1:1 accepted udp:8.8.8.8:53 [tun -> dns]")))
    }
    func testBurstKeepsLatestUniqueConnectionsInOrder() {
        let entries = (0..<10_000).map { log("from tcp:127.0.0.1:1 accepted tcp:host\($0).example:443 [socks >> proxy]") }
        let recent = RecentConnection.recent(entries, previous: [], since: .distantPast)
        XCTAssertEqual(recent.count, 24)
        XCTAssertEqual(recent.first?.host, "host9999.example")
        XCTAssertEqual(recent.last?.host, "host9976.example")
        let duplicate = log("from tcp:127.0.0.1:1 accepted tcp:host9990.example:8443 [socks >> proxy]")
        let updated = RecentConnection.recent([duplicate], previous: recent, since: .distantPast)
        XCTAssertEqual(updated.count, 24); XCTAssertEqual(updated.first?.port, 8443)
        XCTAssertEqual(updated.filter { $0.host == "host9990.example" }.count, 1)
        XCTAssertTrue(RecentConnection.recent(entries, previous: recent, since: .distantFuture).isEmpty)
    }
}
