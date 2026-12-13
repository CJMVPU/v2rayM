import Foundation
import XCTest
import V2rayMDomain
@testable import V2rayMKit

final class NativeMaintenanceTests: XCTestCase {
    func testLegacyCadenceAndGroupScopedFilesystemCleanup() async throws {
        let base = Date()
        var schedule = MaintenanceSchedule(start: base)
        XCTAssertEqual(schedule.ready(at: base + 60, geoHours: 2), [.subscriptions])
        schedule.finish(.subscriptions, .success, at: base + 70)
        XCTAssertEqual(schedule.delay(at: base + 70), 50)
        XCTAssertEqual(schedule.ready(at: base + 3600, geoHours: 2), [.subscriptions, .saveState, .cleanFiles])
        schedule.finish(.cleanFiles, .deferred, at: base + 3600)
        XCTAssertFalse(schedule.ready(at: base + 3604, geoHours: 2).contains(.cleanFiles))
        XCTAssertTrue(schedule.ready(at: base + 3605, geoHours: 2).contains(.cleanFiles))
        XCTAssertEqual(schedule.ready(at: base + 7200, geoHours: 2), [.subscriptions, .saveState, .cleanFiles, .geo])
        schedule.finish(.geo, .failed, at: base + 7200)
        XCTAssertFalse(schedule.ready(at: base + 7499, geoHours: 2).contains(.geo))
        XCTAssertTrue(schedule.ready(at: base + 7500, geoHours: 2).contains(.geo))
        XCTAssertFalse(schedule.ready(at: base + 86460, geoHours: 0).contains(.geo))

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = NativeRuntimeHost(dataDirectory: root, mayContactHelper: false, automaticMaintenance: false)
        try await host.start()
        do {
            try await host.saveGeoPreferences(SettingsValue.object([
                "selectedCoreTypes": .array([]), "useProxy": .bool(false)]))
            let store = NativeConfigurationStore(dataDirectory: root)
            var settings = try await store.readSettings()
            settings["GuiItem"]["AutoUpdateInterval"] = .number(0)
            try await store.writeSettings(settings)
            let fm = FileManager.default
            let configs = root.appendingPathComponent("binConfigs")
            try fm.createDirectory(at: configs, withIntermediateDirectories: true)
            for name in ["Test-old.json","config.json","Test-new.json"] {
                let url = configs.appendingPathComponent(name)
                try Data("{}".utf8).write(to: url)
                if name != "Test-new.json" { try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: url.path) }
            }
            try fm.createSymbolicLink(at: root.appendingPathComponent("guiTemps"), withDestinationURL: configs)
            await host.runMaintenance(now: Date() + 3601)
            XCTAssertFalse(fm.fileExists(atPath: configs.appendingPathComponent("Test-old.json").path))
            XCTAssertTrue(fm.fileExists(atPath: configs.appendingPathComponent("Test-new.json").path))
            XCTAssertTrue(fm.fileExists(atPath: configs.appendingPathComponent("config.json").path))
            try await host.stop()
        } catch { try await host.stop(); throw error }
    }
}
