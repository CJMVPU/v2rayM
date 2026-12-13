import XCTest
@testable import V2rayMKit

final class TransportHealthTests: XCTestCase {
    func testCumulativeCountersOnlyAdvanceOnConsumption() {
        var policy = TransportHealth()
        let now = Date()
        let first = TransportSample(OK: 6, Failed: 3, DNSFailed: 2)
        let second = TransportSample(OK: 8, Failed: 4, DNSFailed: 3)
        _ = policy.consume(first, now: now)
        let delta = policy.consume(second, now: now + 2).0
        XCTAssertEqual(delta.OK, 2)
        XCTAssertEqual(delta.Failed, 1)
        XCTAssertEqual(delta.DNSFailed, 1)
        XCTAssertEqual(policy.consume(second, now: now + 4).0.OK, 0)
        policy.reset(to: second)
        XCTAssertEqual(policy.consume(second, now: now + 6).1, TransportAction())
        XCTAssertNil(HealthEndpoint.validated("https://user:pass@localhost/"))
        XCTAssertNil(HealthEndpoint.validated("http://localhost/"))
    }

    func testIndependentWindowsAndProbeFailuresRequiredForEscalation() {
        var policy = TransportHealth()
        let now = Date()
        let burst = TransportSample(Failed: 60)
        let failed = TransportSample(ProbeMS: -1)
        XCTAssertEqual(policy.observe(burst, now: now), TransportAction(probe: true))
        XCTAssertEqual(policy.observe(failed, now: now + 6), TransportAction())
        XCTAssertEqual(policy.observe(burst, now: now + 8), TransportAction(xhttp: true))
        XCTAssertEqual(policy.observe(burst, now: now + 16), TransportAction(probe: true))
        XCTAssertEqual(policy.observe(failed, now: now + 22), TransportAction())
        XCTAssertTrue(policy.observe(burst, now: now + 24).restart)
        XCTAssertEqual(policy.observe(TransportSample(OK: 5), now: now + 25), TransportAction())
        XCTAssertFalse(policy.observe(burst, now: now + 28).restart)
    }

    func testResolverAndProxyRecoveryStayIndependent() {
        var policy = TransportHealth()
        let now = Date()
        for i in 0...10 {
            let result = policy.observe(TransportSample(DNSFailed: 6, ProbeMS: -1), now: now + Double(i * 2))
            XCTAssertEqual(result.dns, i == 1)
            XCTAssertFalse(result.xhttp || result.restart)
        }
        XCTAssertEqual(policy.observe(TransportSample(Failed: 1), now: now + 90), TransportAction())
        XCTAssertEqual(policy.observe(TransportSample(ProbeMS: -1), now: now + 95), TransportAction())
    }

    func testPackagedHealthIsScopedAndChecksThroughServingProxy() async throws {
        guard let path = ProcessInfo.processInfo.environment["V2RAYM_TEST_SIGNED_APP"] else {
            throw XCTSkip("Requires the signed embedded library")
        }
        let bundle = URL(fileURLWithPath: path)
        let library = try EmbeddedXray(bundle: bundle)
        let id = UUID()
        let config = try SettingsValue.parse(#"{"log":{"loglevel":"none"},"outbounds":[{"tag":"proxy","protocol":"blackhole"}]}"#)
        try await library.start(config: config, assets: bundle.appendingPathComponent("Contents/Resources/Backend/bin"), sessionID: id)
        do {
            let stale = await library.transportSample(for: UUID(), flags: 7)
            XCTAssertNil(stale)
            let initial = await library.transportSample(for: id, flags: 7, endpoint: "https://127.0.0.1:1/")
            XCTAssertEqual(initial?.ProbeMS, 0)
            var probe: Int?
            for _ in 0..<65 {
                try await Task.sleep(for: .milliseconds(100))
                probe = await library.transportSample(for: id)?.ProbeMS
                if probe != 0 { break }
            }
            XCTAssertEqual(probe, -1)
            let running = await library.running
            XCTAssertTrue(running)
        } catch { try await library.stop(); throw error }
        try await library.stop()
        let stopped = await library.transportSample(for: id)
        XCTAssertNil(stopped)
    }
}
