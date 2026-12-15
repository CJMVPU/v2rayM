import XCTest
@testable import TunShared

final class HelperContractTests: XCTestCase {
    private var fixtures: URL {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { root.deleteLastPathComponent() }
        return root.appendingPathComponent("contracts/tun-helper")
    }

    func testActivateTunnelFixtureDecodesAndRoundTrips() throws {
        let input = try Data(contentsOf: fixtures.appendingPathComponent("activate-tunnel-request.json"))
        let request = try DecodedHelperRequest(data: input).request
        XCTAssertEqual(request.action, "activate-tunnel")
        XCTAssertEqual(request.sessionToken, "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: input) as? NSDictionary)
    }

    func testStatusResponseUsesTheSharedWireFixture() throws {
        let input = try Data(contentsOf: fixtures.appendingPathComponent("status-response.json"))
        var response = HelperResponse(state: "running")
        response.supportsTunnelDescriptor = true
        response.supportsTunnelIPv6Address = true
        response.tunnelInterface = "utun7"
        response.leaseAccepted = true
        XCTAssertEqual(try JSONSerialization.jsonObject(with: JSONEncoder().encode(response)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: input) as? NSDictionary)
        XCTAssertEqual(response.protocolVersion, HelperContract.version)
        XCTAssertEqual(HelperContract.actions, ["status", "activate-tunnel", "stop", "cleanup-status"])
        XCTAssertFalse(HelperContract.resourceExtensions.contains("srs"))
    }

    func testDecodedRequestRejectsOversizedWirePayload() {
        let oversized = Data(repeating: 32, count: HelperContract.wireBytes + 1)
        XCTAssertThrowsError(try DecodedHelperRequest(data: oversized))
    }
}
