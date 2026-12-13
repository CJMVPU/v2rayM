import XCTest
@testable import V2rayM
@testable import V2rayMKit

@MainActor final class ConnectionLocationTests: XCTestCase {
    func testCityFollowsDisplayedNodeAndDefaultsToUnknown() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(dataDirectory: root)
        model.profiles = try JSONDecoder().decode([Profile].self, from: Data(#"""
        [{"indexId":"a","remarks":"A","address":"node.invalid","port":1080,"protocol":"socks","network":"raw","coreType":"xray","delay":0,"isCurrent":true,"canTest":true},
         {"indexId":"b","remarks":"B","address":"node.invalid","port":1080,"protocol":"socks","network":"raw","coreType":"xray","delay":0,"isCurrent":false,"canTest":true,"city":"洛杉矶"}]
        """#.utf8))
        func city() -> String { DashboardSnapshot(model: model).nodeCity }
        XCTAssertEqual(city(), "未知")
        model.status = try JSONDecoder().decode(RuntimeStatus.self, from: Data(#"{"currentProfileId":"a","runningProfileId":"b","coreRunning":true,"xrayAvailable":true,"runtimeState":"running"}"#.utf8))
        XCTAssertEqual(city(), "洛杉矶")
        model.profiles[1].city = "  "
        XCTAssertEqual(city(), "未知")
        model.profiles[0].city = "东京"
        model.status?.coreRunning = false
        XCTAssertEqual(city(), "东京")
    }

    func testSessionCursorExcludesOldConnectionsEvenInTheSameSecond() throws {
        var status = try JSONDecoder().decode(RuntimeStatus.self, from: Data(#"{"runningProfileId":"node","coreRunning":true,"xrayAvailable":true,"runtimeState":"running"}"#.utf8))
        status.logStartCursor = 31
        let entries = [31, 32].map {
            LogEntry(timestamp: "2026-11-24T00:00:00Z", source: "core",
                     message: "from test accepted tcp:example.invalid:443 [socks >> proxy]", sequence: Int64($0))
        }
        let session = DashboardMonitor.Session(status)
        XCTAssertEqual(session.currentEntries(entries).compactMap(\.sequence), [32])
        XCTAssertEqual(session.currentEntries(entries).startIndex, 1)
        XCTAssertEqual(entries.count, 2)
        status.logStartCursor = 32
        XCTAssertTrue(DashboardMonitor.Session(status).currentEntries(entries).isEmpty)
        status.logStartCursor = 0
        XCTAssertEqual(Array(DashboardMonitor.Session(status).currentEntries(entries)), entries)
        status.coreRunning = false
        XCTAssertTrue(DashboardMonitor.Session(status).currentEntries(entries).isEmpty)
    }

    func testStatusChangeClearsOldDestinationsBeforeAnyLogOrProfileRead() throws {
        let model = AppModel()
        var status = RuntimeStatus(coreRunning: true, currentProfileId: "node", runningProfileId: "node",
                                   xrayAvailable: true, runtimeState: "running")
        status.coreSessionID = UUID()
        model.status = status
        let entry = LogEntry(timestamp: "2026-11-24T00:00:00Z", source: "core",
                             message: "from test accepted tcp:old.invalid:443 [socks >> proxy]", sequence: 1)
        let recent = try XCTUnwrap(RecentConnection.parse(entry))
        model.dashboard.update(state: status, recent: [recent])
        model.status?.currentProfileId = "selected-only"
        XCTAssertEqual(model.dashboard.connections, [recent])
        model.status?.coreSessionID = UUID()
        XCTAssertTrue(DashboardSnapshot(model: model).connections.isEmpty)
        model.dashboard.update(state: try XCTUnwrap(model.status), recent: [recent])
        model.status?.coreRunning = false
        XCTAssertTrue(model.dashboard.connections.isEmpty)
    }

    func testRecentConnectionsKeepDestinationsAndClearOnSessionChange() throws {
        let monitor = DashboardMonitor()
        var status = try JSONDecoder().decode(RuntimeStatus.self, from: Data(#"{"runningProfileId":"node","coreRunning":true,"xrayAvailable":true,"runtimeState":"running"}"#.utf8))
        let entries = [("private-proxy.invalid", "proxy"), ("private-direct.invalid", "direct"),
                       ("192.0.2.12", "proxy"), ("[2001:db8::57]", "direct")].enumerated().map { index, pair in
            LogEntry(timestamp: "2026-11-24T00:00:00Z", source: "core",
                     message: "from test accepted tcp:\(pair.0):443 [socks >> \(pair.1)]", sequence: Int64(index))
        }
        monitor.update(state: status, recent: RecentConnection.recent(entries, previous: [], since: .distantPast))
        XCTAssertEqual(monitor.connections.map(\.host), ["2001:db8::57", "192.0.2.12", "private-direct.invalid", "private-proxy.invalid"])
        XCTAssertEqual(monitor.connections.map(\.routeTitle), ["直连", "代理", "直连", "代理"])
        status.coreSessionID = UUID()
        monitor.update(state: status, recent: [])
        XCTAssertTrue(monitor.connections.isEmpty)
    }
}
