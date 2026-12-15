import XCTest
@testable import V2rayMKit

private actor TrafficCounters {
    var up: Int64 = 100
    func read() -> [Int64]? {
        defer { up += 20 }
        return [up, 0, 0, 0]
    }
}

final class Release100Tests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var journal: URL { root.appendingPathComponent("native-pending-traffic.json") }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    private func fixture() async throws -> (NativeConfigurationStore, RuntimeDatabase) {
        let store = NativeConfigurationStore(dataDirectory: root)
        try await store.initializeRuntimeStore()
        var settings = try await store.readSettings()
        settings["GuiItem"]["EnableStatistics"] = .bool(true)
        try await store.writeSettings(settings)
        let db = try RuntimeDatabase(url: root.appendingPathComponent("guiConfigs/guiNDB.db"), writable: true)
        _ = try db.query("INSERT INTO ProfileItem(IndexId,Remarks,ConfigType,Address,Port,Alpn) VALUES ('p','Demo',4,'local.invalid',1080,'h2')")
        return (store, db)
    }

    func testCancelledStopStillCommitsFinalCountersExactlyOnce() async throws {
        let (store, db) = try await fixture()
        let sampler = NativeTrafficSampler(store: store, nodeID: "p", statistics: true) { [100, 50, 0, 0] }
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await sampler.stop(flush: true)
        }.value
        let row = try XCTUnwrap(db.query("SELECT TotalUp,TotalDown FROM ServerStatItem").first)
        XCTAssertEqual(row["TotalUp"], .integer(100))
        XCTAssertEqual(row["TotalDown"], .integer(50))
    }

    func testLateCountersCannotWriteAfterStop() async throws {
        let (store, db) = try await fixture()
        let (stream, gate) = AsyncStream<Void>.makeStream()
        let sampler = NativeTrafficSampler(store: store, nodeID: "p", statistics: true,
                                            readTimeout: .milliseconds(30)) {
            // Ignore cancellation until the test explicitly releases both reads.
            await Task {
                for await _ in stream {}
            }.value
            return [10, 20, 0, 0]
        }
        let start = ContinuousClock.now
        let watchdog = Task { try await Task.sleep(for: .seconds(2)); gate.finish() }
        await sampler.stop(flush: true)
        gate.finish()
        watchdog.cancel()
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(try db.query("SELECT * FROM ServerStatItem").isEmpty)
    }

    func testOlderBatchPreservesLatestDayAndMonthlyCountersAndResetsAcrossMonths() async throws {
        let (store, db) = try await fixture()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let nov30 = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 12)))
        let dec14 = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 12)))
        let dec15 = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 15, hour: 12)))

        // Previous month traffic is reset when the new month records its first sample.
        let priorCommitted = try await store.enqueueTraffic(nodeID: "p", up: 900, down: 1800, date: nov30)
        XCTAssertTrue(priorCommitted)
        for (day, amount) in [(dec15, 75), (dec14, 25), (dec15, 5)] {
            let ok = try await store.enqueueTraffic(nodeID: "p", up: Int64(amount), down: Int64(amount * 2), date: day)
            XCTAssertTrue(ok)
        }
        // A late out-of-order batch from the previous month must not pollute December's total.
        let latePriorCommitted = try await store.enqueueTraffic(nodeID: "p", up: 400, down: 800, date: nov30)
        XCTAssertTrue(latePriorCommitted)

        let row = try XCTUnwrap(db.query("SELECT * FROM ServerStatItem").first)
        XCTAssertEqual(row["TotalUp"], .integer(105))
        XCTAssertEqual(row["TotalDown"], .integer(210))
        XCTAssertEqual(row["TodayUp"], .integer(80))
        XCTAssertEqual(row["TodayDown"], .integer(160))
        XCTAssertEqual(row["DateNow"], .integer(try NativeConfigurationStore.statisticsDayTicks(dec15)))
    }

    func testToggleAndStopRetryExactlyOnceAcrossCrash() async throws {
        let (store, db) = try await fixture()
        let counters = TrafficCounters()
        let sampler = NativeTrafficSampler(store: store, nodeID: "p", statistics: true) { await counters.read() }
        _ = try db.query("CREATE TRIGGER reject_write BEFORE INSERT ON ServerStatItem BEGIN SELECT RAISE(ABORT,'test'); END")
        await sampler.setStatistics(false)
        let pending = try Data(contentsOf: journal)
        _ = try db.query("DROP TRIGGER reject_write")
        await sampler.setStatistics(true)
        await sampler.stop(flush: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
        // Simulate death after a successful commit but before unlink.
        try pending.write(to: journal)
        let restored = NativeConfigurationStore(dataDirectory: root)
        let recovered = await restored.recoverTraffic()
        XCTAssertTrue(recovered)
        XCTAssertEqual(try db.query("SELECT TotalUp FROM ServerStatItem").first?["TotalUp"], .integer(120))
    }

    func testFailedStopPersistsAndExplicitClearDiscardsPending() async throws {
        let (store, db) = try await fixture()
        _ = try db.query("CREATE TRIGGER reject_write BEFORE INSERT ON ServerStatItem BEGIN SELECT RAISE(ABORT,'test'); END")
        let sampler = NativeTrafficSampler(store: store, nodeID: "p", statistics: true) { [8, 4, 0, 0] }
        await sampler.stop(flush: true)
        let pending = try Data(contentsOf: journal)
        let restored = NativeConfigurationStore(dataDirectory: root)
        let recovered = await restored.recoverTraffic()
        XCTAssertFalse(recovered)
        try await restored.clearTraffic()
        try pending.write(to: journal)
        _ = try db.query("DROP TRIGGER reject_write")
        let cleared = await restored.recoverTraffic()
        XCTAssertTrue(cleared)
        XCTAssertTrue(try db.query("SELECT * FROM ServerStatItem").isEmpty)
    }

    func testCatalogObservesCityAndALPNAndKeepsOnlyMatchingMeasurements() async throws {
        let (store, db) = try await fixture()
        _ = try db.query("PRAGMA journal_mode=WAL")
        // Open the external writer before read-only observers access the WAL.
        _ = try db.query("UPDATE ProfileItem SET Remarks='WAL'")
        let catalog = try await store.profileCatalog()
        let profile = try XCTUnwrap(catalog.first)
        let original = NativeConfigurationStore.nodeDocument(from: try XCTUnwrap(db.query("SELECT * FROM ProfileItem").first))
        var edited = original
        edited["city"] = .string("洛杉矶")
        try await store.updateProfile(id: "p", original: original, edited: edited)
        let valid = try await store.recordLatency(44, for: profile, original: original)
        XCTAssertTrue(valid)
        let observations = try await store.profileObservations()
        XCTAssertEqual(observations.first?.delay, 44)
        try await store.addTraffic(nodeID: "p", up: 23, down: 17, date: Date())
        let counted = try await store.profileObservations()
        XCTAssertEqual(counted.first?.totalUp, 23)
        XCTAssertEqual(counted.first?.totalDown, 17)
        _ = try db.query("UPDATE ProfileItem SET Alpn='http/1.1'")
        let updated = try await store.profileCatalog()
        XCTAssertEqual(updated.first?.city, "洛杉矶")
        XCTAssertEqual(updated.first?.alpn, "http/1.1")
        let stale = try await store.recordLatency(99, for: profile, original: original)
        XCTAssertFalse(stale)
    }

    func testDedupProtectsDistinctLabelsAndPrefersNamedCities() async throws {
        let (store, db) = try await fixture()
        _ = try db.query("""
            INSERT INTO ProfileItem(IndexId,Remarks,ConfigType,Address,Port,Alpn,City) VALUES
            ('a','A',4,'local.invalid',1080,'h2','洛杉矶'),
            ('b','B',4,'local.invalid',1080,'h2','东京'),
            ('c','C',4,'local.invalid',1080,'h2','东京')
            """)
        let ids = try await store.maintenanceRemovalIDs(group: "", duplicates: true, serving: nil)
        XCTAssertEqual(ids.count, 2)
        XCTAssertTrue(ids.contains("p"))
        XCTAssertFalse(ids.contains("a"))
    }

    func testRestartBudgetChargesAcceptancePerNodeWithGlobalCap() {
        var budget = HealthRestartBudget()
        let now = ContinuousClock.now
        XCTAssertTrue(budget.permits("a", at: now))
        XCTAssertTrue(budget.permits("a", at: now))
        XCTAssertTrue(budget.accept("a", at: now))
        XCTAssertFalse(budget.accept("a", at: now + .seconds(599)))
        XCTAssertTrue(budget.accept("b", at: now + .seconds(599)))
        XCTAssertTrue(budget.accept("c", at: now + .seconds(599)))
        XCTAssertFalse(budget.accept("d", at: now + .seconds(599)))
        XCTAssertTrue(budget.accept("a", at: now + .seconds(600)))
    }

    func testIntervalAndDiagnosticThrottle() {
        var health = TransportHealth()
        let first = TransportSample(DialMS: 120, Fresh: 1, Reused: 9, Slow: 1)
        let sample = TransportSample(Fresh: 1, Reused: 12, Slow: 2, Timeouts: 1).delta(since: first)
        XCTAssertEqual(sample.DialMS, 0)
        XCTAssertEqual([sample.Fresh, sample.Reused, sample.Slow, sample.Timeouts], [0, 3, 1, 1])
        let now = ContinuousClock.now
        XCTAssertTrue(health.reportStall(sample, at: now))
        XCTAssertFalse(health.reportStall(sample, at: now + .seconds(59)))
        XCTAssertTrue(health.reportStall(sample, at: now + .seconds(60)))
    }

    func testCleanupRestrictsStaleBackupWorkspaces() throws {
        let fm = FileManager.default
        for (name, removable) in [("backup.zip", true), ("personal.zip", false)] {
            let dir = root.appendingPathComponent("guiTemps/backup-" + UUID().uuidString)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data().write(to: dir.appendingPathComponent(name))
            try NativeMaintenance.clean(in: root, now: Date() + 8 * 86400)
            XCTAssertEqual(fm.fileExists(atPath: dir.path), !removable)
        }
    }
}
