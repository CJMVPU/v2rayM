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

    func testCombinedFailureDrainsBothPoolsAndRespectsLongerCooldown() {
        var policy = TransportHealth()
        let now = Date()
        let both = TransportSample(Failed: 4, DNSFailed: 3)
        XCTAssertEqual(policy.observe(both, now: now), TransportAction(probe: true))
        XCTAssertEqual(policy.observe(both, now: now + 4).flags, 3)
        for delay in [30, 50, 66, 90] {
            XCTAssertEqual(policy.observe(both, now: now + Double(delay)).flags, 0)
        }
        XCTAssertEqual(policy.observe(both, now: now + 95).flags, 3)
    }

    func testDualTimeoutCanPrecedeXHTTPTimeoutWithoutAuthorizingRestart() {
        var policy = TransportHealth()
        let now = Date()
        let dual = TransportSample(DNSDual: 1)
        let timeout = TransportSample(Failed: 1, Timeouts: 1, ProbeMS: -1)
        for delay in [0.0, 12.0, 24.0, 36.0] {
            let start = now + delay
            XCTAssertEqual(policy.observe(dual, now: start).flags, 0)
            let result = policy.observe(timeout, now: start + 6)
            XCTAssertEqual(result.flags, delay == 12 ? 3 : 0)
            XCTAssertFalse(result.restart)
        }
        var isolated = TransportHealth()
        for delay in [0.0, 20.0, 40.0] {
            _ = isolated.observe(dual, now: now + delay)
            XCTAssertEqual(isolated.observe(timeout, now: now + delay + 11).flags, 0)
        }
    }

    func testDNSCooldownDoesNotBlockDelayedXHTTPRecovery() {
        var policy = TransportHealth()
        let now = Date()
        let dns = TransportSample(DNSFailed: 2, DNSDual: 1)
        let xhttp = TransportSample(Failed: 1, Timeouts: 1, ProbeMS: -1)
        var renewals = [Int]()
        for time in stride(from: 0, through: 132, by: 12) {
            let start = now + Double(time)
            let first = policy.observe(dns, now: start)
            let second = policy.observe(xhttp, now: start + 6)
            XCTAssertFalse(first.restart || second.restart)
            XCTAssertEqual(first.dns, [12, 72, 132].contains(time))
            XCTAssertFalse(second.dns)
            if second.xhttp { renewals.append(time + 6) }
        }
        XCTAssertEqual(renewals, [18, 114])
    }

    func testDNSReportsRetainThrottledDeltasWithoutReplayingFailures() throws {
        var policy = TransportHealth()
        let now = Date(), instant = ContinuousClock.now
        var totals = TransportSample(DNSSingle: 1)
        _ = policy.consume(totals, now: now)
        XCTAssertTrue(try XCTUnwrap(policy.takeDNSReport(now: now, at: instant)).contains("单路超时 1 "))
        XCTAssertTrue(policy.reportStall(TransportSample(Slow: 1), at: instant))
        for t in [3, 32, 59] {
            totals.DNSSingle = t + 1
            totals.DNSJoined = t * 2
            _ = policy.consume(totals, now: now + Double(t))
            XCTAssertNil(policy.takeDNSReport(now: now + Double(t), at: instant + .seconds(t)))
        }
        totals.DNSRenewals = 2
        policy.reset(to: totals)
        let (idle, action) = policy.consume(totals, now: now + 60)
        XCTAssertEqual(idle.DNSSingle + idle.DNSJoined + idle.DNSRenewals, 0)
        XCTAssertEqual(action, TransportAction())
        let report = try XCTUnwrap(policy.takeDNSReport(now: now + 60, at: instant + .seconds(60)))
        XCTAssertTrue(report.contains("单路超时 59 同查询双路超时 0 合并等待 118 换池 2"))
        XCTAssertNil(policy.takeDNSReport(now: now + 120, at: instant + .seconds(120)))
        totals.DNSDual = 2
        _ = policy.consume(totals, now: now + 121)
        let next = try XCTUnwrap(policy.takeDNSReport(now: now + 121, at: instant + .seconds(121)))
        XCTAssertTrue(next.contains("单路超时 0 同查询双路超时 2 合并等待 0 换池 0"))
    }

    func testStandaloneJoinsAreReportedWithoutTriggeringHealthActions() throws {
        var policy = TransportHealth()
        let now = Date()
        let (_, action) = policy.consume(TransportSample(DNSJoined: 9), now: now)
        XCTAssertEqual(action, TransportAction())
        let message = try XCTUnwrap(policy.takeDNSReport(now: now))
        XCTAssertTrue(message.contains("合并等待 9"))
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
