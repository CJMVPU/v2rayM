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
        return sample
    }

    var summary: String {
        "XHTTP 成功 \(OK) 失败 \(Failed) 可用 \(Available)，新建 \(Fresh) 复用 \(Reused) 慢复用 \(Slow) 超时 \(Timeouts)，建连 \(DialMS)ms，TLS \(TLSMS)ms，响应头 \(HeaderMS)ms，DoH 成功 \(DNSOK) 失败 \(DNSFailed) 耗时 \(DNSMS)ms"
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

    mutating func consume(_ totals: TransportSample, now: Date) -> (TransportSample, TransportAction) {
        let sample = totals.delta(since: previous)
        previous = totals
        return (sample, observe(sample, now: now))
    }

    mutating func reset(to totals: TransportSample?) {
        let baseline = totals ?? previous
        self = TransportHealth()
        previous = baseline
    }

    private var nextDiagnostic = ContinuousClock.now
    mutating func reportStall(_ sample: TransportSample, at now: ContinuousClock.Instant = .now) -> Bool {
        guard (sample.Slow > 0 || sample.Timeouts > 0), now >= nextDiagnostic else { return false }
        nextDiagnostic = now + .seconds(60)
        return true
    }

    private var lastXFailure: Date?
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
        if badDNS {
            if let previous = lastDNSFailure, now.timeIntervalSince(previous) <= 45, now >= dnsAfter {
                action.dns = true
                dnsAfter = now.addingTimeInterval(60)
            }
            lastDNSFailure = now
        } else if sample.DNSOK > 0 { lastDNSFailure = nil }
        if (bad || badDNS) && !action.restart && now >= probeAfter {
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
