import Foundation
import Darwin
import ServiceManagement
import TunShared
import V2rayMApplication
import V2rayMDomain

extension NativeRuntimeHost {
    public func runtimeStatus() async throws -> RuntimeStatus {
        try requireActive()
        return try await state()
    }

    public func logTail(after: Int64, limit: Int) async throws -> LogTail {
        try requireActive()
        await collectCoreLogs()
        return history.tail(after: after, limit: limit)
    }

    public func profileMetadata() async throws -> [Profile] {
        try requireActive()
        return try await store.profileCatalog()
    }
    public func profileObservations() async throws -> [ProfileObservation] {
        try requireActive()
        return try await store.profileObservations()
    }
    public func profileDocument(id: String) async throws -> SettingsValue {
        try requireActive()
        return try await store.profileDocument(id: id)
    }
    public func routingProfiles() async throws -> [RoutingProfile] {
        try requireActive()
        return try await store.cachedRoutes()
    }

    func state() async throws -> RuntimeStatus {
        let snapshot = try await store.statusSnapshot()
        let settings = snapshot.settings
        let selected = settings["IndexId"].text
        if operation == nil { await refreshHealthEndpoint(settings) }
        if let session = serving, operation == nil {
            let running = await embedded?.running == true
            if serving?.sessionID == session.sessionID, operation == nil, !running {
                operation = "cleanup"
                defer { operation = nil }
                try await disconnect()
                failure = "core_exited"
            }
        }
        let version = embedded?.displayVersion ?? bundledXrayVersion
        var state = RuntimeStatus(coreRunning: serving != nil, xrayAvailable: version != nil,
                                  runtimeState: runtimeState)
        state.currentProfileId = selected.isEmpty ? nil : selected
        state.currentProfileName = snapshot.name
        state.runningProfileId = serving?.id
        state.runningProfileName = serving?.name
        state.coreStartedAt = serving?.started
        state.coreSessionID = serving?.sessionID
        state.logStartCursor = serving?.logStartCursor
        state.configuredProxyPort = settings["Inbound"].items.first.flatMap { Int($0["LocalPort"].text) }
        state.runningProxyEndpoints = serving?.endpoints
        state.runningProxyPort = serving?.endpoints?.preferredPort
        state.coreProcessIds = serving.map { [$0.pid] } ?? []
        state.runtimeFailure = runtimeFailure
        state.statisticsEnabled = settings["GuiItem"]["EnableStatistics"].flag
        state.trafficEnabled = settings["GuiItem"]["DisplayRealTimeSpeed"].flag || state.statisticsEnabled == true
        state.traffic = state.trafficEnabled == true ? await trafficSampler?.snapshot(at: Date()) : nil
        state.installedXrayVersion = version
        return state
    }

    public func tunStatus(_ mode: TunStatusReadMode) async throws -> MacTunStatus {
        try requireActive()
        let tunSettings = try await store.statusSettings()["TunModeItem"]
        try requireActive()
        let enabled = tunSettings["EnableTun"].flag
        let session = currentTunID
        let poll = helperObservation.begin()
        var result: HelperResponse
        if !mayContactHelper {
            result = HelperResponse(success: false, code: "helper_isolated", state: "unavailable")
        } else if mode == .verifyHelper || enabled || serving?.tun == true {
            result = await helper.status(fresh: mode != .normal, requiresIPv6: tunSettings["EnableIPv6Address"].flag)
            try Task.checkCancellation()
        } else {
            // Reading registration is passive. Polling XPC would wake the privileged daemon in proxy mode.
            let registered = SMAppService.daemon(plistName: "io.github.CJMVPU.v2rayM.tun-helper.plist").status == .enabled
            result = HelperResponse(success: registered, code: registered ? "ok" : "helper_unavailable",
                                    state: registered ? "ready" : "unavailable")
        }
        try requireActive()
        if session != currentTunID { return try await tunStatus(mode) }
        if let session {
            if helperObservation.record(result, for: session, poll: poll) {
                history.append(source: "core", lines: result.logs)
            } else if let latest = helperObservation.response(for: session) { result = latest }
        }
        return MacTunStatus(platformSupported: true, helperAvailable: result.success, helperCode: result.code,
                            helperState: result.success ? "ready" : result.state, enabled: enabled,
                            supportedCores: ["xray"], coreSource: "embedded-xray",
                            runtimeState: runtimeState,
                            privilegedCoreProcessIds: [],
                            confirmedInactiveSessionID: result.success && ["idle", "stopped"].contains(result.state) ? session : nil,
                            tunnelForwardingPID: session != nil && result.success && result.state == "running" ? Int(getpid()) : nil)
    }

    public func logPage(_ page: Int, size: Int, filter: String?) async throws -> LogPage {
        try requireActive()
        await collectCoreLogs()
        return history.page(page, size: size, filter: filter)
    }
}
