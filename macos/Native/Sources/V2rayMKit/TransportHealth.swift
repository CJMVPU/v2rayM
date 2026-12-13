import Foundation

public enum TransportMaintenanceResult: Sendable {
    case healthy, renewed, busy, unsupported, staleSession, cancelled, unhealthy
}

public protocol TransportMaintenance: Sendable {
    func maintainTransport(session: UUID, wake: Bool) async -> TransportMaintenanceResult
    func restartForHealth(session: UUID) async throws
}

/// A proposal consumes nothing. Charge only accepted recovery operations, not
/// user restarts, wake renewals, rejected requests or stale observations.
struct HealthRestartBudget {
    private var accepted: [String: ContinuousClock.Instant] = [:]

    func permits(_ node: String, at now: ContinuousClock.Instant = .now) -> Bool {
        let recent = accepted.filter { $0.value.duration(to: now) < .seconds(600) }
        return recent[node] == nil && recent.count < 3
    }

    mutating func accept(_ node: String, at now: ContinuousClock.Instant = .now) -> Bool {
        guard permits(node, at: now) else { return false }
        accepted = accepted.filter { $0.value.duration(to: now) < .seconds(600) }
        accepted[node] = now
        return true
    }
}

struct TransportSample: Decodable, Sendable {
    var OK = 0, Failed = 0, Available = 0, DialMS = 0, TLSMS = 0, HeaderMS = 0
    var Fresh = 0, Reused = 0, Slow = 0, Timeouts = 0
    var DNSOK = 0, DNSFailed = 0, DNSMS = 0, ProbeMS = 0
    var DNSSingle = 0, DNSDual = 0, DNSJoined = 0, DNSRenewals = 0
    func delta(since previous: Self) -> Self {
        var sample = self
        sample.OK = max(0, OK - previous.OK)
        sample.Failed = max(0, Failed - previous.Failed)
        sample.Fresh = max(0, Fresh - previous.Fresh)
        sample.Reused = max(0, Reused - previous.Reused)
        sample.Slow = max(0, Slow - previous.Slow)
        sample.Timeouts = max(0, Timeouts - previous.Timeouts)
        sample.DNSOK = max(0, DNSOK - previous.DNSOK)
        sample.DNSFailed = max(0, DNSFailed - previous.DNSFailed)
        sample.DNSSingle = max(0, DNSSingle - previous.DNSSingle)
        sample.DNSDual = max(0, DNSDual - previous.DNSDual)
        sample.DNSJoined = max(0, DNSJoined - previous.DNSJoined)
        sample.DNSRenewals = max(0, DNSRenewals - previous.DNSRenewals)
        return sample
    }

    var summary: String {
        "XHTTP 成功 \(OK) 失败 \(Failed) 可用 \(Available)，新建 \(Fresh) 复用 \(Reused) 慢复用 \(Slow) 超时 \(Timeouts)，建连 \(DialMS)ms，TLS \(TLSMS)ms，响应头 \(HeaderMS)ms，DoH 成功 \(DNSOK) 失败 \(DNSFailed) 耗时 \(DNSMS)ms"
    }
}

/// Health decisions use individual samples. Logging keeps its own interval so
/// quiet polls, rate limiting and interleaved pool operations do not lose counts.
private struct DNSDiagnostics {
    var single = 0, dual = 0, joined = 0, renewals = 0
    var start: Date?
    var next = ContinuousClock.now

    mutating func add(_ delta: TransportSample, now: Date) {
        if start == nil { start = now }
        single += delta.DNSSingle
        dual += delta.DNSDual
        joined += delta.DNSJoined
        renewals += delta.DNSRenewals
    }

    mutating func take(now: Date, at instant: ContinuousClock.Instant) -> String? {
        guard let start, instant >= next, single > 0 || dual > 0 || joined > 0 || renewals > 0 else { return nil }
        let interval = "\(start.formatted(date: .omitted, time: .standard)) 至 \(now.formatted(date: .omitted, time: .standard))"
        let line = "DoH 查询统计（\(interval)）单路超时 \(single) 同查询双路超时 \(dual) 合并等待 \(joined) 换池 \(renewals)"
        self = DNSDiagnostics()
        self.start = now
        next = instant + .seconds(60)
        return line
    }
}

struct TransportAction: Equatable {
    var xhttp = false, dns = false, probe = false, restart = false
    var flags: Int32 { (xhttp ? 1 : 0) | (dns ? 2 : 0) }
}

/// The counters are deltas. A burst within one poll counts as one observation.
/// No traffic and a failed check of a single HTTPS endpoint cannot trigger restart.
struct TransportHealth {
    private var previous = TransportSample()
    private var diagnostics = DNSDiagnostics()

    mutating func consume(_ totals: TransportSample, now: Date) -> (TransportSample, TransportAction) {
        let sample = totals.delta(since: previous)
        previous = totals
        diagnostics.add(sample, now: now)
        return (sample, observe(sample, now: now))
    }

    mutating func reset(to totals: TransportSample?) {
        let baseline = totals ?? previous
        // A wake or endpoint edit changes the decision baseline within the
        // same session. A new serving session creates a fresh TransportHealth.
        diagnostics.add(baseline.delta(since: previous), now: Date())
        let retained = diagnostics
        self = TransportHealth()
        diagnostics = retained
        previous = baseline
    }

    private var nextDiagnostic = ContinuousClock.now
    mutating func reportStall(_ sample: TransportSample, at now: ContinuousClock.Instant = .now) -> Bool {
        guard (sample.Slow > 0 || sample.Timeouts > 0), now >= nextDiagnostic else { return false }
        nextDiagnostic = now + .seconds(60)
        return true
    }

    mutating func takeDNSReport(now: Date, at instant: ContinuousClock.Instant = .now) -> String? {
        diagnostics.take(now: now, at: instant)
    }

    private var lastXFailure: Date?
    private var pendingDualTimeout: Date?
    private var lastSharedFailure: Date?
    private var lastDNSFailure: Date?
    private var lastRenewal: Date?
    private var failedChecks = 0
    private var probeAfter = Date.distantPast
    private var renewAfter = Date.distantPast
    private var dnsAfter = Date.distantPast

    mutating func observe(_ sample: TransportSample, now: Date) -> TransportAction {
        var action = TransportAction()
        let bad = sample.Failed >= 2 && sample.Failed > sample.OK
        let badDNS = sample.DNSFailed >= 2 && sample.DNSFailed > sample.DNSOK
        if let date = lastXFailure, now.timeIntervalSince(date) > 45 {
            lastXFailure = nil
            failedChecks = 0
            lastRenewal = nil
        }
        if sample.ProbeMS > 0 || (sample.OK > 0 && !bad) {
            failedChecks = 0
            lastRenewal = nil
            lastXFailure = nil
        } else if sample.ProbeMS < 0, lastXFailure != nil {
            failedChecks += 1
        }
        if bad {
            if lastXFailure != nil, now >= renewAfter {
                action.xhttp = true
                lastRenewal = now
                renewAfter = now.addingTimeInterval(90)
            }
            if let lastRenewal, now.timeIntervalSince(lastRenewal) >= 10,
               failedChecks >= 2, sample.OK == 0 {
                action.restart = true
            }
            lastXFailure = now
        }
        // A DNS race can fail before the shared XHTTP header timeout. Two
        // correlated windows justify a drain, never a session restart by themselves.
        if sample.DNSDual > 0 { pendingDualTimeout = now }
        else if sample.DNSOK > 0 || sample.ProbeMS > 0 { pendingDualTimeout = nil }
        let recentDual = pendingDualTimeout.map { (0...10).contains(now.timeIntervalSince($0)) } ?? false
        let shared = (bad && badDNS) || (recentDual && (bad || (sample.Timeouts > 0 && sample.OK == 0)))
        if shared {
            pendingDualTimeout = nil
            if let previous = lastSharedFailure, now.timeIntervalSince(previous) <= 45,
               now >= renewAfter {
                action.xhttp = true
                renewAfter = now.addingTimeInterval(90)
            }
            lastSharedFailure = now
        } else if sample.OK > 0 || sample.DNSOK > 0 {
            lastSharedFailure = nil
        }
        if shared && action.xhttp && now >= dnsAfter {
            action.dns = true
            dnsAfter = now.addingTimeInterval(60)
        } else if badDNS && !shared {
            if let previous = lastDNSFailure, now.timeIntervalSince(previous) <= 45, now >= dnsAfter {
                action.dns = true
                dnsAfter = now.addingTimeInterval(60)
            }
            lastDNSFailure = now
        } else if sample.DNSOK > 0 { lastDNSFailure = nil }
        if (bad || badDNS || shared) && !action.restart && now >= probeAfter {
            action.probe = true
            probeAfter = now.addingTimeInterval(15)
        }
        return action
    }
}

public enum HealthEndpoint {
    public static func validated(_ raw: String) -> String? {
        guard let url = try? SubscriptionDownload.address(raw), url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil, !raw.contains("\0") else { return nil }
        return url.absoluteString
    }
}
