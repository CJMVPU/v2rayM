import XCTest
@testable import V2rayMKit

final class NodeKindAndFoundationTests: XCTestCase {
    func testNodeKindRawValuesAndCapabilitiesStayStable() {
        XCTAssertEqual(NodeKind.vMess.rawValue, 1)
        XCTAssertEqual(NodeKind.custom.rawValue, 2)
        XCTAssertEqual(NodeKind.shadowsocks.rawValue, 3)
        XCTAssertEqual(NodeKind.socks.rawValue, 4)
        XCTAssertEqual(NodeKind.vless.rawValue, 5)
        XCTAssertEqual(NodeKind.trojan.rawValue, 6)
        XCTAssertEqual(NodeKind.hysteria2.rawValue, 7)
        XCTAssertEqual(NodeKind.tuic.rawValue, 8)
        XCTAssertEqual(NodeKind.wireGuard.rawValue, 9)
        XCTAssertEqual(NodeKind.http.rawValue, 10)
        XCTAssertEqual(NodeKind.anytls.rawValue, 11)
        XCTAssertEqual(NodeKind.naive.rawValue, 12)
        XCTAssertEqual(NodeKind.outbound.rawValue, 13)
        XCTAssertEqual(NodeKind.masque.rawValue, 14)
        XCTAssertEqual(NodeKind.policyGroup.rawValue, 101)
        XCTAssertEqual(NodeKind.proxyChain.rawValue, 102)

        for kind in NodeKind.allCases {
            XCTAssertEqual(NodeKind(canonicalName: kind.canonicalName), kind)
        }
        XCTAssertTrue(NodeKind.vless.isOrdinaryXray)
        XCTAssertTrue(NodeKind.masque.supportsXray)
        XCTAssertFalse(NodeKind.tuic.supportsXray)
        XCTAssertFalse(NodeKind.naive.supportsXray)
        XCTAssertTrue(NodeKind.policyGroup.isGroup)
        XCTAssertTrue(NodeKind.proxyChain.dependsOnGraph)
        XCTAssertTrue(NodeKind.outbound.dependsOnGraph)
        XCTAssertFalse(NodeKind.custom.supportsDirectLatencyTest)
        XCTAssertTrue(NodeKind.vless.supportsDirectLatencyTest)
        XCTAssertEqual(ProfileTransfer.kinds[NodeKind.shadowsocks.rawValue], "ss")
        XCTAssertEqual(ProfileTransfer.kinds[NodeKind.wireGuard.rawValue], "wireguard")
    }

    func testEmbeddedXrayDisplayVersionParsesAnyBindRevision() {
        XCTAssertEqual(EmbeddedXray.displayVersion("Xray 26.12.22 (Xray, Penetrates Everything.) cb0b20e-v2raym-darwin-bind7 (go1.27.3 darwin/arm64)"),
                       "26.12.22（修复版 M7）")
        XCTAssertEqual(EmbeddedXray.displayVersion("Xray 26.12.22 deadbeef-v2raym-darwin-bind12"),
                       "26.12.22（修复版 M12）")
        XCTAssertEqual(EmbeddedXray.displayVersion("Xray 26.12.22 (go1.27.3 darwin/arm64)"),
                       "26.12.22")
        XCTAssertNil(EmbeddedXray.displayVersion("invalid"))
    }

    func testRuntimeLogUsesCanonicalUTCTimestamps() {
        let log = NativeRuntimeLog()
        log.append(source: "runtime", lines: ["started"])
        let entry = log.tail(after: 0, limit: 10).items.first
        XCTAssertEqual(entry?.timestamp.hasSuffix("Z"), true)
        XCTAssertNotNil(DashboardStatus.date(entry?.timestamp))
    }
}
