import Foundation
import V2rayMKit

extension NativeCheck {
    static func checkSettingsEditor(_ api: NativeRuntimeHost) async throws {
        let initial: SettingsValue = try await api.settings()
        let beforePassive: RuntimeStatus = try await api.runtimeStatus()
        var app = initial["app"]
        app["enableStatistics"] = .bool(!app["enableStatistics"].flag)
        try await api.saveSettings(.application, app)
        var speed = initial["speedTest"]
        speed["speedTestTimeout"] = .number(15)
        try await api.saveSettings(.speedTest, speed)
        let afterPassive: RuntimeStatus = try await api.runtimeStatus()
        let passive: SettingsValue = try await api.settings()
        try require(passive["app"]["enableStatistics"] == app["enableStatistics"]
            && passive["speedTest"]["speedTestTimeout"] == .number(15), "Single application and speed-test edits persist")
        try require(beforePassive.coreSessionID == afterPassive.coreSessionID, "Passive settings and statistics refresh do not restart core")
        var core = passive["core"]
        core["mux4RayConcurrency"] = .number(0)
        core["mux4RayXudpConcurrency"] = .number(0)
        try await api.saveSettings(.core, core)
        var normalized: SettingsValue = try await api.settings()
        try require(normalized["core"]["mux4RayConcurrency"] == .null
            && normalized["core"]["mux4RayXudpConcurrency"] == .null, "Zero Mux values normalize to disabled nullable values")
        normalized["application"] = normalized["app"]
        let beforeRoundTrip: RuntimeStatus = try await api.runtimeStatus()
        try await api.saveSettings(.apply, normalized)
        try await api.saveSettings(.coreTypes, SettingsValue.object(["mappings": normalized["coreTypes"]]))
        try await api.saveSettings(.routing, SettingsValue.object(["domainStrategy": normalized["domainStrategy"]]))
        let afterRoundTrip: RuntimeStatus = try await api.runtimeStatus()
        try require(beforeRoundTrip.coreSessionID == afterRoundTrip.coreSessionID,
            "Nullable Mux bulk save and unchanged mapping/strategy edits do not restart core")
    }

    static func checkConfigurationProfiles(_ api: NativeRuntimeHost, running: Bool) async throws {
        let profiles: SettingsValue = try await api.configurationProfiles(.dns)
        guard var dns = profiles.items.first(where: { $0["coreType"].text.lowercased() == "xray" }) else { throw ClientFailure("dns_fixture_missing") }
        let beforeDns: RuntimeStatus = try await api.runtimeStatus()
        dns["enabled"] = .bool(true)
        dns["normalDNS"] = .string("{\"servers\":[\"9.9.9.9\"]}")
        try await api.saveConfigurationProfile(.dns, dns)
        let afterDns: RuntimeStatus = try await api.runtimeStatus()
        try require(afterDns.coreRunning == running && (!running || beforeDns.coreSessionID != afterDns.coreSessionID),
            "Active DNS change applies to the running core and preserves stopped intent")
        dns["remarks"] = .string(dns["remarks"].text + " checked")
        dns["tunDNS"] = .string("{\"servers\":[\"8.8.4.4\"]}")
        try await api.saveConfigurationProfile(.dns, dns)
        let afterOtherMode: RuntimeStatus = try await api.runtimeStatus()
        let savedProfiles: SettingsValue = try await api.configurationProfiles(.dns)
        let savedDns = savedProfiles.items.first(where: { $0["id"] == dns["id"] })!
        try require(savedDns["tunDNS"] == dns["tunDNS"] && afterOtherMode.coreSessionID == afterDns.coreSessionID,
            "Editing TUN DNS and metadata preserves the active normal-mode core")
        let templates: SettingsValue = try await api.configurationProfiles(.template)
        guard var template = templates.items.first(where: { $0["coreType"].text.lowercased() == "xray" }),
              !template["enabled"].flag else { throw ClientFailure("disabled_template_fixture_missing") }
        template["remarks"] = .string(template["remarks"].text + " checked")
        template["tunConfig"] = .string("{\"outbounds\":[]}")
        try await api.saveConfigurationProfile(.template, template)
        let afterTemplate: RuntimeStatus = try await api.runtimeStatus()
        let savedTemplates: SettingsValue = try await api.configurationProfiles(.template)
        let savedTemplate = savedTemplates.items.first(where: { $0["id"] == template["id"] })!
        try require(savedTemplate["tunConfig"] == template["tunConfig"] && afterTemplate.coreSessionID == afterOtherMode.coreSessionID,
            "Disabled template edits persist without restarting the core")
    }

    static func checkSettings(_ api: NativeRuntimeHost, running: Bool, unavailablePort: Int? = nil) async throws {
        var draft: SettingsValue = try await api.settings()
        let oldHidden = draft["core"]["enableFinalFragment"]
        draft["application"] = draft["app"]
        draft["application"]["enableStatistics"] = .bool(false)
        draft["application"]["displayRealTimeSpeed"] = .bool(true)
        let oldLevel = draft["core"]["loglevel"].text
        draft["core"]["loglevel"] = .string(oldLevel == "info" ? "warning" : "info")
        let tun: SettingsValue = try await api.settingsSection(.nativeTun)
        draft["nativeTun"] = tun
        draft["nativeTun"]["mtu"] = .number(1500)
        try await api.saveSettings(.apply, draft)
        let after: SettingsValue = try await api.settings()
        try require(after["core"]["loglevel"] == draft["core"]["loglevel"] && after["core"]["enableFinalFragment"] == oldHidden, "Parameters save and preserve hidden upstream options")
        let savedTun: SettingsValue = try await api.settingsSection(.nativeTun)
        try require(savedTun["mtu"] == .number(1500), "Native TUN settings persist in the same parameter transaction")
        try await checkSettingsEditor(api)
        if !running {
            for mtu in [1280, 1408, 1500, 4064, 9000, 65535, 1420] {
                draft["nativeTun"]["mtu"] = .number(Double(mtu))
                try await api.saveSettings(.apply, draft)
                let saved: SettingsValue = try await api.settingsSection(.nativeTun)
                try require(saved["mtu"] == .number(Double(mtu)), "MTU preset/custom value round-trips: \(mtu)")
            }
        }
        var invalid = draft; invalid["nativeTun"]["mtu"] = .number(0)
        do {
            try await api.saveSettings(.apply, invalid)
            throw ClientFailure("invalid_tun_settings_accepted")
        } catch let error as ClientFailure {
            try require(error.code == "mac_tun_settings_invalid", "Invalid native TUN settings rejected")
        }
        invalid["nativeTun"]["mtu"] = .number(65536)
        do {
            try await api.saveSettings(.apply, invalid)
            throw ClientFailure("invalid_tun_settings_accepted")
        } catch let error as ClientFailure {
            try require(error.code == "mac_tun_settings_invalid", "MTU above 65535 rejected")
        }
        var simple: SettingsValue = try await api.settingsSection(.simpleDNS)
        simple["useSystemHosts"] = .bool(!simple["useSystemHosts"].flag)
        try await api.saveSettings(.simpleDNS, simple)
        let simpleAfter: SettingsValue = try await api.settingsSection(.simpleDNS)
        try require(simpleAfter == simple, "Simple DNS options survive round trip")
        let profiles: SettingsValue = try await api.configurationProfiles(.dns)
        guard var xray = profiles.items.first(where: { $0["coreType"].text.lowercased() == "xray" }) else { throw ClientFailure("dns_profile_not_found") }
        xray["normalDNS"] = .string("{\"servers\":[\"1.1.1.1\"]}")
        xray["tunDNS"] = .string("{\"servers\":[\"1.0.0.1\"]}")
        try await api.saveConfigurationProfile(.dns, xray)
        let dnsAfter: SettingsValue = try await api.configurationProfiles(.dns)
        let saved = dnsAfter.items.first(where: { $0["coreType"].text.lowercased() == "xray" })!
        try require(saved["normalDNS"] == xray["normalDNS"] && saved["tunDNS"] == xray["tunDNS"], "Normal and native TUN DNS are stored independently")
        try await checkConfigurationProfiles(api, running: running)
        let beforeRoutes: SettingsValue = try await api.routeDocuments()
        let draftRoute = RoutingDraft.newProfile()
        let acknowledgedRoute = try await api.saveRoute(id: nil, draftRoute)
        let createdRoutes: SettingsValue = try await api.routeDocuments()
        try require(!acknowledgedRoute.isEmpty && createdRoutes.items.contains(where: { $0["id"].text == acknowledgedRoute }),
            "Route creation acknowledgement carries the durable identity before list refresh")
        try require(createdRoutes.items.count == beforeRoutes.items.count + 1, "New route creates a separate record")
        for old in beforeRoutes.items {
            try require(createdRoutes.items.first(where: { $0["id"] == old["id"] }) == old, "Creating a route preserves every original route")
        }
        if let added = createdRoutes.items.first(where: { new in !beforeRoutes.items.contains(where: { $0["id"] == new["id"] }) }) {
            let routeID = added["id"].text
            let customRules = SettingsValue.array([
                .object(["id": .string("fixture-a"), "type": .string("field"), "port": .string("443"), "outboundTag": .string("direct"), "process": .array([.string("fixture-process")])]),
                .object(["id": .string("fixture-b"), "type": .string("field"), "port": .string("80"), "outboundTag": .string("direct")])])
            let beforeRuleEdit: RuntimeStatus = try await api.runtimeStatus()
            try await api.editRules(routeID, .save(customRules, append: false))
            try await api.editRules(routeID, .move(id: "fixture-a", direction: "bottom", position: -1))
            let moved = try await api.routingRules(id: routeID)
            try require(moved.items.last?["id"].text == "fixture-a" && moved.items.last?["process"] == customRules.items.first?["process"], "Routing move preserves full matcher fields")
            try await api.importRules(routeID, content: #"[{"Id":"fixture-c","Port":"53","OutboundTag":"direct"}]"#, append: true)
            try await api.editRules(routeID, .delete(id: "fixture-b"))
            let remainingRules = try await api.routingRules(id: routeID)
            try require(remainingRules.items.map { $0["id"].text } == ["fixture-a", "fixture-c"], "Routing append and delete preserve order")
            let afterRuleEdit: RuntimeStatus = try await api.runtimeStatus()
            try require(beforeRuleEdit.coreSessionID == afterRuleEdit.coreSessionID, "Inactive routing changes do not restart core")
        }
        let routes: SettingsValue = try await api.routeDocuments()
        if var route = routes.items.first(where: { $0["isActive"].flag }) {
            let id = route["id"].text
            let rules: SettingsValue = try await api.routingRules(id: id)
            route["ruleSet"] = rules
            route["remarks"] = .string(route["remarks"].text + " checked")
            try await api.saveRoute(id: id, route)
            let savedRules: SettingsValue = try await api.routingRules(id: id)
            try require(savedRules == rules, "Routing profile metadata edit preserves full ordered rules and IDs")
            let beforeNoOp: RuntimeStatus = try await api.runtimeStatus()
            try await api.saveRoute(id: id, route)
            try await api.activateRoute(id)
            let afterNoOp: RuntimeStatus = try await api.runtimeStatus()
            try require(beforeNoOp.coreSessionID == afterNoOp.coreSessionID, "Unchanged active profile save and activation do not restart core")
            if let first = savedRules.items.first {
                let beforeMove: RuntimeStatus = try await api.runtimeStatus()
                try await api.editRules(id, .move(id: first["id"].text, direction: "top", position: -1))
                let afterMove: RuntimeStatus = try await api.runtimeStatus()
                try require(beforeMove.coreSessionID == afterMove.coreSessionID, "No-op active rule move does not restart core")
            }
        }
        if running {
            let templates: SettingsValue = try await api.configurationProfiles(.template)
            guard var broken = templates.items.first(where: { $0["coreType"].text.lowercased() == "xray" }) else {
                throw ClientFailure("template_fixture_missing")
            }
            let beforeFailure: RuntimeStatus = try await api.runtimeStatus()
            broken["enabled"] = .bool(true)
            broken["config"] = .string("{")
            do {
                try await api.saveConfigurationProfile(.template, broken)
                throw ClientFailure("broken_template_accepted")
            } catch let error as ClientFailure {
                try require(error.code == "settings_core_apply_failed", "Invalid runtime template reports settings apply failure")
            }
            let restoredTemplates: SettingsValue = try await api.configurationProfiles(.template)
            let restoredRuntime: RuntimeStatus = try await api.runtimeStatus()
            try require(restoredTemplates == templates, "Failed runtime apply restores persisted template snapshot")
            try require(restoredRuntime.coreRunning && restoredRuntime.coreProcessIds?.isEmpty == false
                && restoredRuntime.currentProfileId == beforeFailure.currentProfileId,
                "Launch failure restores original running profile after configuration rollback")
            if let unavailablePort {
                let beforePortEdit: SettingsValue = try await api.settings()
                var occupiedInbound = beforePortEdit["inbound"]
                occupiedInbound["localPort"] = .number(Double(unavailablePort))
                occupiedInbound["secondLocalPortEnabled"] = .bool(false)
                occupiedInbound["newPort4LAN"] = .bool(false)
                do {
                    try await api.saveSettings(.inbound, occupiedInbound)
                    throw ClientFailure("occupied_port_accepted")
                } catch let error as ClientFailure {
                    try require(error.code == "settings_core_apply_failed", "Occupied fixture port rejects runtime settings apply")
                }
                let afterPortEdit: SettingsValue = try await api.settings()
                let afterPortFailure: RuntimeStatus = try await api.runtimeStatus()
                try require(afterPortEdit["inbound"] == beforePortEdit["inbound"], "Preflight failure restores persisted inbound settings")
                try require(afterPortFailure.coreRunning && afterPortFailure.coreSessionID == restoredRuntime.coreSessionID,
                    "Preflight failure keeps healthy original core process")
            }
        }
        let status: RuntimeStatus = try await api.runtimeStatus()
        try require(status.coreRunning == running, "Settings preserve stopped/running core intent")
    }
}
