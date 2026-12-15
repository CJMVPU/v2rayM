import Foundation
import V2rayMApplication
import V2rayMDomain

extension NativeRuntimeHost {
    @discardableResult func runMaintenance(now: Date = Date()) async -> TimeInterval {
        guard initialized, !closing, let settings = try? await store.statusSettings() else { return 60 }
        let interval = Int(settings["GuiItem"]["AutoUpdateInterval"].text) ?? 0
        for action in schedule.ready(at: now, geoHours: interval) {
            guard !Task.isCancelled, !closing else { return 60 }
            guard operation == nil, action != .subscriptions || tasks.subscriptionUpdate == nil,
                  action != .geo || (tasks.updateTask == nil && tasks.regionTask == nil) else {
                schedule.finish(action, .deferred, at: Date())
                continue
            }
            do {
                switch action {
                case .subscriptions:
                    let now = Date()
                    subscriptionRetry = subscriptionRetry.filter { $0.value > now }
                    var subscriptionFailed = false
                    for item in try await store.subscriptions() {
                        guard !Task.isCancelled, !closing else { return 60 }
                        guard item.enabled, !item.url.isEmpty, item.autoUpdateInterval > 0, subscriptionRetry[item.id] == nil,
                              now.timeIntervalSince1970 - Double(item.updateTime) >= Double(item.autoUpdateInterval) * 60,
                              tasks.subscriptionUpdate == nil else { continue }
                        try await updateSubscriptions(id: item.id, useProxy: true)
                        await tasks.subscriptionUpdate?.value
                        if subscriptionRetry[item.id] != nil { subscriptionFailed = true }
                    }
                    if subscriptionFailed { throw ClientFailure("subscription_update_failed") }
                case .saveState:
                    try await mutate("checkpoint") { try await store.checkpoint() }
                case .cleanFiles:
                    let logs = dataDirectory.appendingPathComponent("guiLogs")
                    if FileManager.default.fileExists(atPath: logs.path), bundledXrayVersion != nil {
                        try await loadEmbedded().maintainLogDirectory(logs)
                    }
                    guard operation == nil, !closing else { throw ClientFailure("operation_in_progress") }
                    try NativeMaintenance.clean(in: dataDirectory, now: Date())
                case .geo:
                    guard NativeGeoUpdatePreferences.settings(settings)["geoFilesSelected"].flag else {
                        schedule.finish(action, .success, at: Date())
                        continue
                    }
                    if settings["CheckUpdateItem"]["UpdateViaProxy"].flag,
                       (try? ruleEndpoints(true)) == nil {
                        schedule.finish(action, .failed, at: Date())
                        continue
                    }
                    try submitGeoUpdate(useProxy: nil)
                    await tasks.updateTask?.value
                    guard latestGeoProgress?.success == true else { throw ClientFailure("geo_update_failed") }
                }
                schedule.finish(action, .success, at: Date())
            } catch {
                if Task.isCancelled || closing { return 60 }
                schedule.finish(action, .failed, at: Date())
                history.append(source: "task", lines: [(error as? ClientFailure)?.code ?? "maintenance_failed"])
            }
        }
        return schedule.delay(at: Date())
    }
}
