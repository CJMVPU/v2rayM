import Foundation

public enum TransportMaintenanceResult: Sendable {
    case unavailable, healthy, restart
}

public protocol TransportMaintenance: Sendable {
    func maintainTransport(session: UUID, wake: Bool) async -> TransportMaintenanceResult
}

struct TransportSample: Decodable, Sendable {
    var OK = 0, Failed = 0, Available = 0, DialMS = 0, TLSMS = 0, HeaderMS = 0
    var DNSOK = 0, DNSFailed = 0, DNSMS = 0, ProbeMS = 0
    var summary: String {
        "XHTTP 成功 \(OK) 失败 \(Failed) 可用 \(Available)，建连 \(DialMS)ms，TLS \(TLSMS)ms，响应头 \(HeaderMS)ms，DoH 成功 \(DNSOK) 失败 \(DNSFailed) 耗时 \(DNSMS)ms"
    }
}

struct TransportAction: Equatable {
    var xhttp = false, dns = false, probe = false, restart = false
    var flags: Int32 { (xhttp ? 1 : 0) | (dns ? 2 : 0) }
}

/// The counters are deltas. A burst within one poll counts as one observation.
/// No traffic and a failed check of a single HTTPS endpoint cannot trigger restart.
struct TransportHealth {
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
