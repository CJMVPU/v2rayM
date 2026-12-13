import Foundation
import V2rayMKit

extension NativeCheck {
    static func checkProfileCatalog(_ api: NativeRuntimeHost, group: Subscription, profiles: [Profile]) async throws -> String {
        guard let original = profiles.first else { throw ClientFailure("fixture_node_missing") }
        try await api.copyProfiles([original.id, original.id])
        let copied: [Profile] = try await api.profiles(group: "", search: nil)
        guard let copy = copied.first(where: { node in !profiles.contains(where: { $0.id == node.id }) }) else {
            throw ClientFailure("copied_node_missing")
        }
        try require(copied.count == profiles.count + 1, "Copy deduplicates requested IDs and persists one new node")
        try await api.moveProfiles([copy.id], to: group.id)
        let grouped: [Profile] = try await api.profiles(group: group.id, search: nil)
        try require(grouped.contains(where: { $0.id == copy.id }), "Move copied node into subscription group")
        try await api.moveProfiles([copy.id], to: "")
        try await api.selectGroup("")
        try await api.moveProfile(copy.id, direction: "top", position: -1)
        let reordered: [Profile] = try await api.profiles(group: "", search: nil)
        try require(reordered.first?.id == copy.id, "Reorder persists copied node at top")
        try await api.sortProfiles(group: "", column: "Remarks", ascending: true)
        let sorted: [Profile] = try await api.profiles(group: "", search: nil)
        try require(sorted.count == copied.count && Set(sorted.map(\.id)) == Set(copied.map(\.id)), "Sort retains every node identity")
        try await api.sortProfiles(group: "", column: "Remarks", ascending: false)
        let descending: [Profile] = try await api.profiles(group: "", search: nil)
        try require(descending.map(\.remarks) == Array(sorted.map(\.remarks).reversed()), "Sort persists ascending and descending name order")
        try await api.testProfiles([copy.id], action: .tcping)
        var completedProbe = false
        for _ in 0..<100 {
            let operations = try await api.activeOperations()
            if !operations.contains("speedtest") { completedProbe = true; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(completedProbe, "Loopback TCP probe completes through application coordinator")
        try await api.cancelSpeedTests()
        try await api.testLatency(copy.id)
        var completedSingleProbe = false
        for _ in 0..<100 {
            let operations = try await api.activeOperations()
            if !operations.contains("speedtest") { completedSingleProbe = true; break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try require(completedSingleProbe, "Single-node latency endpoint owns one background lease")
        let metadata: [Profile] = try await api.profileMetadata()
        let observations: [ProfileObservation] = try await api.profileObservations()
        let complete: [Profile] = try await api.profiles(group: "", search: nil)
        try require(metadata.map(\.id) == complete.map(\.id), "Lightweight metadata preserves node identity and ordering")
        try require(observations.first(where: { $0.indexId == copy.id })?.delay == complete.first(where: { $0.id == copy.id })?.delay,
            "Fast observation endpoint reports the completed probe without reloading node documents")
        let export = SettingsValue.object(["profileIds": .array([.string(copy.id)]), "includeShareUris": .bool(true),
            "base64ShareUris": .bool(true), "includeInnerUri": .bool(true), "includeClientConfig": .bool(true)])
        let exported = try await api.exportProfiles(export)
        let formats = Set(exported.map { $0["format"].text })
        try require(formats == Set(["share-uri-base64", "inner-uri", "client-config"]), "Export produces all requested formats")
        return copy.id
    }

    static func checkProfileEditing(_ backend: NativeRuntimeHost, profiles: [Profile], proxyPort: Int) async throws {
        // Set an isolated local port and route local test traffic through the selected outbound.
        try await backend.saveSettings(.inbound, NativeCheck.fixtureInbound(port: proxyPort))
        try await backend.saveRoute(id: nil, .object(["remarks": .string("Native loopback fixture route"),
            "ruleSet": .string(#"[{"port":"0-65535","outboundTag":"proxy"}]"#)]))
        let routes = try await backend.routingProfiles()
        guard let fixtureRoute = routes.first(where: { $0.remarks == "Native loopback fixture route" }) else {
            throw ClientFailure("fixture_route_missing")
        }
        try await backend.activateRoute(fixtureRoute.id)
        if let item = profiles.first {
            try await backend.selectProfile(item.id, connect: false)
            let selected: RuntimeStatus = try await backend.runtimeStatus()
            try require(!selected.coreRunning && selected.currentProfileId == item.id,
                        "Selecting a node while off does not start a proxy core")
        }
        if let item = profiles.first {
            let original: SettingsValue = try await backend.profileDocument(id: item.id)
            var draft = ProfileDocument(original)
            draft.value["remarks"] = .string("Edited node fixture")
            draft.value["transportExtra"] = .string("{\"Path\":\"/preserved-path\",\"Host\":\"example.invalid\"}")
            try await backend.saveProfile(id: item.id, original: original, edited: try draft.validated())
            let saved: SettingsValue = try await backend.profileDocument(id: item.id)
            try require(saved["remarks"].text == "Edited node fixture" && saved["transportExtra"] == draft.value["transportExtra"], "Node editor saves identity and transport fields")
            var retired = saved; retired["coreType"] = .number(24)
            do {
                try await backend.saveProfile(id: item.id, original: saved, edited: retired)
                throw ClientFailure("retired_engine_accepted")
            } catch let failure as ClientFailure {
                try require(failure.code == "xray_only_profile_required", "Backend rejects retired engine without overwriting node")
            }
            let unchanged: SettingsValue = try await backend.profileDocument(id: item.id)
            try require(unchanged == saved, "Rejected node edit preserves stored data")
        }
    }
}
