import Foundation
import MachO
import V2rayMKit

extension NativeCheck {
    static func checkLifecycle(bundle: URL, data: URL, fixturePort: Int, proxyPort: Int, socksPort: Int) async throws {
        let backend = NativeRuntimeHost(bundle: bundle, dataDirectory: data, mayContactHelper: false, automaticMaintenance: false)
        do {
            try await backend.start()
            async let initial: RuntimeStatus = backend.runtimeStatus()
            async let nodes: [Profile] = backend.profiles(group: nil, search: nil)
            async let subscriptions: [Subscription] = backend.subscriptions()
            let baseline = try await (initial, nodes, subscriptions)
            let lazyCore = !(0..<_dyld_image_count()).contains { index in
                _dyld_get_image_name(index).map { String(cString: $0).hasSuffix("/libV2rayMXray.dylib") } ?? false
            }
            try require(lazyCore && baseline.0.xrayAvailable && baseline.0.installedXrayVersion != nil,
                        "Cold status reads the packaged version without mapping the Go library")
            try require(!baseline.0.coreRunning && baseline.1.isEmpty && baseline.2.isEmpty, "Fresh data isolation")
            let tunnel = try await backend.tunStatus(.normal)
            try require(tunnel.platformSupported && !tunnel.enabled && !tunnel.isRunning,
                        "TUN status distinguishes saved mode from a running tunnel")
            try await backend.setTunEnabled(false)
            let disabled = try await backend.tunStatus(.normal)
            try require(!disabled.enabled && disabled.privilegedCoreProcessIds.isEmpty,
                        "TUN can be disabled through the native API without starting a core")
            let collision = NativeRuntimeHost(bundle: bundle, dataDirectory: data, mayContactHelper: false, automaticMaintenance: false)
            do { _ = try await collision.startClient(); throw ClientFailure("collision_not_rejected") }
            catch let failure as ClientFailure { try require(failure.code == "runtime_data_in_use", "Duplicate owner rejected") }
            let stillHealthy: RuntimeStatus = try await backend.runtimeStatus()
            try require(!stillHealthy.coreRunning, "Original backend survives collision")
            try await backend.saveSubscription(id: nil, .object(["remarks": .string("Local fixture"), "url": .string("http://127.0.0.1:\(fixturePort)/subscription")]))
            let groups: [Subscription] = try await backend.subscriptions()
            try require(groups.count == 1, "Create subscription")
            let group = groups[0]
            try await backend.saveSubscription(id: group.id, .object(["remarks": .string("Edited fixture"), "url": .string(group.url)]))
            try await backend.updateSubscriptions(id: group.id, useProxy: false)
            var imported: [Profile] = []
            for _ in 0..<100 {
                imported = try await backend.profiles(group: "", search: nil)
                if !imported.isEmpty { break }
                try await Task.sleep(for: .milliseconds(200))
            }
            try require(imported.count == 1 && imported[0].subscriptionName == "Edited fixture", "Subscription downloads nodes")
            try await backend.importProfiles("socks://127.0.0.1:\(socksPort)#Manual%20fixture", group: "", isSubscription: false)
            let profiles: [Profile] = try await backend.profiles(group: "", search: nil)
            try require(profiles.count == 2, "Import manual node")
            let copiedProfileId = try await checkProfileCatalog(backend, group: group, profiles: profiles)
            try await checkProfileEditing(backend, profiles: profiles, proxyPort: proxyPort)
            try await checkSettings(backend, running: false)
            try await checkTraffic(backend, profiles: profiles, proxyPort: proxyPort, fixturePort: fixturePort)
            try await backend.selectProfile(copiedProfileId, connect: true)
            try await backend.deleteProfiles([copiedProfileId])
            let afterRemoval: RuntimeStatus = try await backend.runtimeStatus()
            let afterRemovalNodes: [Profile] = try await backend.profiles(group: "", search: nil)
            try require(afterRemoval.coreRunning && afterRemoval.currentProfileId != copiedProfileId
                && !afterRemovalNodes.contains(where: { $0.id == copiedProfileId }), "Delete running node and restart a remaining node")
            try await backend.stopCore()
            if let manual = profiles.first(where: { $0.subscriptionId?.isEmpty != false }) {
                try await backend.deleteProfiles([manual.id])
            }
            try await backend.deleteSubscription(group.id)
            let remaining: [Subscription] = try await backend.subscriptions()
            try require(remaining.isEmpty, "Delete subscription")
            let remainingNodes: [Profile] = try await backend.profiles(group: "", search: nil)
            try require(remainingNodes.isEmpty, "Delete manual and subscription nodes")
            try await backend.stop()
            let reopened = try await collision.startClient()
            let renewed: RuntimeStatus = try await reopened.runtimeStatus()
            try require(!renewed.coreRunning, "A new native host reopens the data after shutdown")
            try await collision.stop()
            let alive = await backend.isRunning; try require(!alive, "Owned runtime graceful exit")
            print("Native integration passed: process ownership, subscriptions, nodes, settings, Xray traffic and shutdown.")

        } catch {
            try? await backend.stop(); throw error
        }
    }
}
