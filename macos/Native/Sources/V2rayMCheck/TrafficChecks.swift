import Foundation
import V2rayMKit

extension NativeCheck {
    static func checkLoopbackHTTP(server: Int, proxy: Int, requests: Int = 1, label: String) throws {
        let request = Process()
        request.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        request.arguments = ["-q", "--silent", "--fail", "--fail-early", "--max-time", "10", "--noproxy", "",
                             "--proxy", "http://127.0.0.1:\(proxy)"]
            + Array(repeating: "http://native-check.invalid:\(server)/traffic", count: requests)
        // The loopback peer returns a short fixed payload. Keep even the 40-request
        // probe below the pipe capacity and bound the entire batch, not just each URL.
        let output = Pipe()
        request.standardOutput = output
        request.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        request.terminationHandler = { _ in done.signal() }
        try request.run()
        guard done.wait(timeout: .now() + 20) == .success else {
            if request.isRunning { request.terminate() }
            throw ClientFailure("check_timeout", label)
        }
        let payload = try output.fileHandleForReading.readToEnd() ?? Data()
        let expected = String(repeating: "v2rayM-local-traffic-ok", count: requests)
        try require(request.terminationStatus == 0 && String(decoding: payload, as: UTF8.self) == expected, label)
    }

    static func checkTraffic(_ backend: NativeRuntimeHost, profiles: [Profile], proxyPort: Int, fixturePort: Int) async throws {
        var firstCoreLog: LogEntry?
        for item in profiles {
            try await backend.selectProfile(item.id, connect: true)
            let status: RuntimeStatus = try await backend.runtimeStatus()
            try require(status.coreRunning && status.currentProfileId == item.id && status.runningProxyPort == proxyPort, "Select and start node")
            if firstCoreLog == nil {
                do {
                    try await backend.setTunEnabled(true)
                    throw ClientFailure("isolated_tun_enable_accepted")
                } catch let failure as ClientFailure where failure.code == "mac_tun_helper_unavailable" {}
                let afterRejection = try await backend.runtimeStatus()
                let mode = try await backend.tunStatus(.normal)
                try require(!mode.enabled && afterRejection.coreRunning && afterRejection.coreSessionID == status.coreSessionID,
                            "Rejected TUN enable preserves the ordinary proxy session")
                try await backend.startCore()
                let repeated: RuntimeStatus = try await backend.runtimeStatus()
                try require(repeated.coreSessionID == status.coreSessionID, "Starting the serving node is idempotent")
                try await backend.selectProfile(item.id, connect: true)
                let reselected: RuntimeStatus = try await backend.runtimeStatus()
                try require(reselected.coreSessionID != nil && reselected.coreSessionID == status.coreSessionID,
                            "Selecting the already serving node preserves its connections")
                do {
                    try await backend.selectProfile(item.id, connect: false)
                    throw ClientFailure("running_selection_without_connect_accepted")
                } catch let failure as ClientFailure {
                    try require(failure.code == "core_selection_requires_stop", "Selection without connecting requires a stopped core")
                }
                do {
                    try await backend.selectProfile("missing-\(UUID().uuidString)", connect: true)
                    throw ClientFailure("missing_node_selection_accepted")
                } catch let failure as ClientFailure {
                    try require(failure.code == "profile_not_found", "Missing node selection fails clearly")
                }
                let unchanged: RuntimeStatus = try await backend.runtimeStatus()
                try require(unchanged.coreSessionID == status.coreSessionID && unchanged.currentProfileId == item.id,
                    "Rejected selection preserves the serving core and selected node")
            }
            var runningEdit: SettingsValue = try await backend.profileDocument(id: item.id)
            let originalEdit = runningEdit
            let preservedTransport = runningEdit["transportExtra"]
            runningEdit["remarks"] = .string("Running edit " + item.id)
            try await backend.saveProfile(id: item.id, original: originalEdit, edited: runningEdit)
            let editedStatus: RuntimeStatus = try await backend.runtimeStatus()
            let editedDocument: SettingsValue = try await backend.profileDocument(id: item.id)
            try require(editedStatus.coreRunning && editedStatus.currentProfileId == item.id
                && editedStatus.coreSessionID == status.coreSessionID
                && editedStatus.runningProfileName == runningEdit["remarks"].text
                && editedDocument["remarks"] == runningEdit["remarks"]
                && editedDocument["transportExtra"] == preservedTransport,
                "Renaming the serving node updates its live name and preserves the session and transport fields")
            try checkLoopbackHTTP(server: fixturePort, proxy: proxyPort, label: "Real core HTTP proxy traffic")
            if firstCoreLog == nil {
                let tail: LogTail = try await backend.logTail(after: 0, limit: 10000)
                firstCoreLog = tail.items.first(where: { $0.source == "core" })
            }
        }
        try await checkSettings(backend, running: true, unavailablePort: fixturePort)
        try await checkCountersAndShutdown(backend, proxyPort: proxyPort, fixturePort: fixturePort, firstCoreLog: firstCoreLog)
    }

    private static func checkCountersAndShutdown(_ backend: NativeRuntimeHost, proxyPort: Int, fixturePort: Int,
                                                 firstCoreLog: LogEntry?) async throws {
        var hasTrafficSample = false
        var trend = TrafficTrend()
        var trafficDiagnostic = ""
        for _ in 0..<40 {
            let sampled: RuntimeStatus = try await backend.runtimeStatus()
            let now = Date()
            trend.record(sampled, now: now)
            trafficDiagnostic = "enabled=\(String(describing: sampled.trafficEnabled)), running=\(sampled.coreRunning), "
                + "startedAt=\(String(describing: sampled.coreStartedAt)), parsedStart=\(String(describing: DashboardStatus.date(sampled.coreStartedAt))), "
                + "sample=\(String(describing: sampled.traffic)), parsedAt=\(String(describing: DashboardStatus.date(sampled.traffic?.sampledAt))), "
                + "trendCount=\(trend.samples.count), now=\(now)"
            if sampled.trafficEnabled == true,
               DashboardStatus.date(sampled.coreStartedAt) != nil,
               DashboardStatus.duration(since: sampled.coreStartedAt, now: now) != "—",
               let rates = sampled.traffic?.rates(at: now), rates.allSatisfy({ $0 >= 0 }),
               !trend.plotSamples(at: now).isEmpty {
                hasTrafficSample = true; break
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        try require(hasTrafficSample, "Dashboard receives fresh nonnegative Xray traffic rates with sampling interval; " + trafficDiagnostic)
        let versionStatus: RuntimeStatus = try await backend.runtimeStatus()
        try require(versionStatus.installedXrayVersion?.isEmpty == false, "Dashboard reads installed Xray version from actual binary")
        var statisticsDraft: SettingsValue = try await backend.settings()
        statisticsDraft["application"] = statisticsDraft["app"]
        statisticsDraft["application"]["enableStatistics"] = .bool(true)
        try await backend.saveSettings(.apply, statisticsDraft)
        try checkLoopbackHTTP(server: fixturePort, proxy: proxyPort, requests: 40,
                              label: "Generate loopback traffic for cumulative dashboard counters")
        var cumulativeTraffic: Double = 0
        for _ in 0..<40 {
            let counted: [Profile] = try await backend.profiles(group: "", search: nil)
            cumulativeTraffic = counted.reduce(0) { $0 + ($1.totalUp ?? 0) + ($1.totalDown ?? 0) }
            if cumulativeTraffic > 0 { break }
            try await Task.sleep(for: .milliseconds(200))
        }
        try require(cumulativeTraffic > 0, "Dashboard cumulative traffic increases with actual Xray proxy traffic")
        if ProcessInfo.processInfo.environment["V2RAYM_CHECK_RESOURCES"] == "1" {
            let before: RuntimeStatus = try await backend.runtimeStatus()
            try await backend.submitGeoUpdate(useProxy: false)
            var completed: ModuleUpdateProgress?
            for _ in 0..<750 {
                if let current = try await backend.geoUpdateProgress(), current.isComplete {
                    completed = current; break
                }
                try await Task.sleep(for: .milliseconds(200))
            }
            try require(completed?.success == true, "Independent Geo update completed" + (completed?.detail.map { ": " + $0 } ?? ""))
            let after: RuntimeStatus = try await backend.runtimeStatus()
            try require(after.coreRunning && before.currentProfileId == after.currentProfileId
                && before.coreSessionID != after.coreSessionID, "Serving core reloads after Geo replacement")
            try checkLoopbackHTTP(server: fixturePort, proxy: proxyPort, label: "Proxy traffic survives Geo reload")
        }
        try await backend.stopCore()
        let stopped: RuntimeStatus = try await backend.runtimeStatus()
        try require(!stopped.coreRunning && stopped.traffic == nil, "Disconnect core clears displayed traffic")
        let retainedProfiles: [Profile] = try await backend.profiles(group: "", search: nil)
        try require(retainedProfiles.reduce(0) { $0 + ($1.totalUp ?? 0) + ($1.totalDown ?? 0) } >= cumulativeTraffic, "Stopping proxy retains cumulative dashboard traffic")
        let retained: LogTail = try await backend.logTail(after: 0, limit: 10000)
        try require(firstCoreLog != nil && retained.items.contains(where: { $0.id == firstCoreLog?.id }),
                    "Core switching and stopping retain earlier log entries and stable identifiers")
        let deltaTail: LogTail = try await backend.logTail(after: retained.latestSequence, limit: 10000)
        try require(deltaTail.items.allSatisfy({ ($0.sequence ?? 0) > retained.latestSequence }),
                    "Incremental polling returns only new log entries")
    }
}
