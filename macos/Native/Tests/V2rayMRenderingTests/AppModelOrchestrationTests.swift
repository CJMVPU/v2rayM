import XCTest
import Foundation
import Combine
import SwiftUI
import AppKit
@testable import V2rayMKit
@testable import V2rayM

@MainActor final class AppModelOrchestrationTests: XCTestCase {
    func testNativeWindowModelImportsSelectsEditsAndReopens() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        func model() -> AppModel {
            AppModel(backend: NativeRuntimeHost(dataDirectory: directory, mayContactHelper: false, automaticMaintenance: false),
                     proxy: RuntimeFixtureProxy(), clock: RuntimeFixtureClock(), network: RuntimeFixtureNetwork(),
                     dataDirectory: directory, checkTunnel: {})
        }
        let first = model()
        await first.connect()
        XCTAssertTrue(first.ready)
        try await first.importNodes("socks://user:p%3Ass@127.0.0.1:10891#One\nvless://local-id@127.0.0.1:10892?type=xhttp&path=%2Ffixture#Two")
        await first.waitForObservations()
        XCTAssertEqual(first.profiles.map(\.remarks), ["One", "Two"])
        let selected = try XCTUnwrap(first.profiles.first)
        first.select(selected)
        await settle(first)
        XCTAssertEqual(first.status?.currentProfileId, selected.id)
        XCTAssertEqual(first.status?.coreRunning, false)
        let original = try await first.profileDocument(id: selected.id)
        XCTAssertEqual(original["password"].text, "p:ss")
        var edited = original
        edited["remarks"] = .string("Renamed")
        let committed = try await first.saveProfile(id: selected.id, original: original, edited: edited)
        XCTAssertEqual(committed, edited)
        var stale = original
        stale["remarks"] = .string("Outdated")
        do {
            try await first.saveProfile(id: selected.id, original: original, edited: stale)
            XCTFail("A stale editor must not overwrite the committed edit")
        } catch let error as ClientFailure { XCTAssertEqual(error.code, "profile_edit_conflict") }
        let closed = await first.shutdown()
        XCTAssertTrue(closed)
        let reopened = model()
        await reopened.connect()
        await reopened.waitForObservations()
        XCTAssertEqual(reopened.status?.currentProfileId, selected.id)
        XCTAssertEqual(reopened.profiles.first?.remarks, "Renamed")
        let persisted = try await reopened.profileDocument(id: selected.id)
        XCTAssertEqual(persisted, edited)
        let finished = await reopened.shutdown()
        XCTAssertTrue(finished)
    }

    func testManualGeoDownloadKeepsRuntimeAndFinishesEvenIfStatusReadFails() async {
        let (model, api, _, _, clock, _) = await fixture()
        await api.setUpdatePhase("downloading")
        model.updateGeoFiles()
        await model.waitForOperation()
        await model.waitForObservations()
        let startReads = await api.count(.status)
        clock.advance(3)
        await model.pollOnce()
        let endReads = await api.count(.status)
        XCTAssertGreaterThan(endReads, startReads, "Ordinary runtime polling must continue during file transfer")
        XCTAssertEqual(model.lastStatusRefresh, clock.now())
        await api.setGeoProgressFailure(true)
        clock.advance(3)
        await model.pollOnce()
        XCTAssertEqual(model.lastStatusRefresh, clock.now())
        XCTAssertNotNil(model.moduleUpdateError)
        XCTAssertTrue(model.moduleUpdateActive)
        await api.setGeoProgressFailure(false)
        await api.fail(.status)
        await model.pollOnce()
        XCTAssertTrue(model.moduleUpdateActive)
        XCTAssertNil(model.moduleUpdateError, "A runtime status failure is not a GeoData observation failure")
        await api.setUpdatePhase("completed")
        await model.pollOnce()
        XCTAssertFalse(model.moduleUpdateActive, "A failed status read must not conceal a terminal update")
        _ = await model.shutdown()
    }

    func testAutomaticGeoUpdateTracksBackendTaskAndPreventsDuplicateSubmission() async {
        let (model, api, _, _, clock, _) = await fixture()
        await api.setUpdatePhase("downloading")
        clock.advance(3)
        await model.pollOnce()
        await model.waitForObservations()
        XCTAssertTrue(model.moduleUpdateActive)
        model.updateGeoFiles()
        await model.waitForOperation()
        let submissions = await api.geoSubmissions
        XCTAssertTrue(submissions.isEmpty, "The scheduled job should own the update UI")
        await api.setUpdatePhase("completed")
        await model.pollOnce()
        XCTAssertFalse(model.moduleUpdateActive)
        _ = await model.shutdown()
    }

    func testIndividualGeoUpdateSubmitsWithoutChangingUpdatePreferences() async {
        let (model, api, _, _, _, _) = await fixture()
        XCTAssertEqual(model.status?.coreRunning, false)
        model.updateGeoFiles()
        await model.waitForOperation()
        let requests = await api.geoSubmissions
        XCTAssertEqual(requests, [nil])
        _ = await model.shutdown()
    }

    func testAcknowledgedCreateReturnsIdentityDespiteFailedStatusRefresh() async throws {
        let (model, api, _, _, _, _) = await fixture()
        await api.fail(.status)
        let response = try await model.settingsWrite { try await $0.saveRoute(id: nil, .object([:])) }
        XCTAssertEqual(response, "created-id")
        XCTAssertNotNil(model.observationErrors["runtime"])
        _ = await model.shutdown()
    }

    func testMetadataIsNotReloadedAtTelemetryFrequencyButCommandsForceRefresh() async throws {
        let (model, api, _, _, clock, _) = await fixture()
        let path = RuntimeFixtureAPI.Call.metadata
        let initial = await api.count(path)
        let readings = await api.count(.observations)
        clock.advance(6)
        try await model.refresh(forceMetadata: false)
        await model.waitForObservations()
        let metadata = await api.count(path)
        let observations = await api.count(.observations)
        XCTAssertEqual(metadata, initial)
        XCTAssertEqual(observations, readings + 1)
        try await model.refresh()
        await model.waitForObservations()
        let refreshed = await api.count(path)
        XCTAssertEqual(refreshed, initial + 1)
        _ = await model.shutdown()
    }
    func testParsedLogBatchDoesNotAdvanceCursorAcrossSessionChange() async throws {
        let api = RuntimeFixtureAPI(), held = HeldConnectionBatch()
        let model = AppModel(backend: RuntimeFixtureBackend(api), proxy: RuntimeFixtureProxy(),
                             clock: RuntimeFixtureClock(), network: RuntimeFixtureNetwork(),
                             connectionParser: held, checkTunnel: {})
        try await api.startCore()
        await api.setLogHosts(["old.invalid", "first.invalid", "second.invalid", "first.invalid"])
        await model.connect()
        let deadline = ContinuousClock.now + .seconds(2)
        while !(await held.held), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let suspended = await held.held
        XCTAssertTrue(suspended)
        await api.restartFixture(at: "2026-11-25T00:00:00Z")
        model.status?.coreStartedAt = "2026-11-25T00:00:00Z"
        await held.release()
        await model.waitForObservations()
        XCTAssertTrue(model.logs.isEmpty)
        XCTAssertTrue(model.dashboard.connections.isEmpty)
        try await model.refresh()
        await model.waitForObservations()
        let firstReads = await api.count(.initialLogs)
        XCTAssertEqual(firstReads, 2)
        XCTAssertEqual(model.logs.map(\.message), ["old.invalid", "first.invalid", "second.invalid", "first.invalid"].map { "from app accepted tcp:" + $0 + ":443 [socks >> proxy]" })
        XCTAssertEqual(model.dashboard.connections.map(\.host), ["first.invalid", "second.invalid"])
        _ = await model.shutdown()
    }

    func testUnchangedObservationsAllowSelectionChangesButSkipIdlePublications() async throws {
        let (model, api, _, _, clock, _) = await fixture()
        await api.selectFixture("first")
        try await model.refresh()
        await model.waitForObservations()
        XCTAssertEqual(model.profiles.filter(\.isCurrent).map(\.id), ["first"])
        XCTAssertEqual(model.profiles.first?.delay, 10)
        var publications = 0
        let subscription = model.profileState.$profiles.dropFirst().sink { _ in publications += 1 }
        defer { subscription.cancel() }
        clock.advance(6)
        try await model.refresh(forceMetadata: false)
        await model.waitForObservations()
        XCTAssertEqual(publications, 0)
        await api.selectFixture("second")
        clock.advance(6)
        try await model.refresh(forceMetadata: false)
        await model.waitForObservations()
        XCTAssertEqual(model.profiles.filter(\.isCurrent).map(\.id), ["second"])
        XCTAssertEqual(publications, 1)
        _ = await model.shutdown()
    }

    func testSettingsHomeRequestPreservesDirtyDraftAndReturnsToHome() async throws {
        let (model, _, _, _, _, _) = await fixture()
        var home = 0, overview = 0
        func page(_ request: Int) -> some View {
            SettingsEditor(pane: .routing, navigationRequest: request, navigate: { home += 1 }, close: { overview += 1 })
                .environmentObject(model).frame(width: 860, height: 580)
        }
        let host = NSHostingView(rootView: page(0))
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        func buttons(in view: NSView) -> [NSButton] {
            ([view as? NSButton].compactMap { $0 }) + view.subviews.flatMap(buttons)
        }
        func respond(_ label: String) async throws {
            await waitUntil { window.attachedSheet?.contentView.map { buttons(in: $0).contains { $0.title == label } } ?? false }
            let sheet = try XCTUnwrap(window.attachedSheet?.contentView)
            let button = try XCTUnwrap(buttons(in: sheet).first { $0.title == label })
            button.performClick(nil)
            await waitUntil { window.attachedSheet == nil }
        }
        // The fixture has no routes. Loading the editor creates an unsaved first draft.
        try await Task.sleep(for: .milliseconds(250))
        host.rootView = page(1)
        try await respond("继续编辑")
        XCTAssertEqual(home, 0)
        host.rootView = page(2)
        try await respond("放弃修改")
        XCTAssertEqual(home, 1)
        XCTAssertEqual(overview, 0)
    }

    func fixture() async -> (AppModel, RuntimeFixtureAPI, RuntimeFixtureBackend, RuntimeFixtureProxy, RuntimeFixtureClock, RuntimeFixtureNetwork) {
        let api = RuntimeFixtureAPI(), proxy = RuntimeFixtureProxy(), clock = RuntimeFixtureClock(), network = RuntimeFixtureNetwork()
        let backend = RuntimeFixtureBackend(api)
        let model = AppModel(backend: backend, proxy: proxy, clock: clock, network: network, checkTunnel: {})
        await model.connect(); await model.waitForObservations()
        return (model, api, backend, proxy, clock, network)
    }
    func settle(_ model: AppModel) async {
        await model.waitForOperation()
        XCTAssertFalse(model.busy)
        await model.waitForObservations()
    }
    func waitUntil(_ condition: () async -> Bool) async {
        for _ in 0..<1000 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Expected suspended fixture request")
    }
    func testShutdownDrainsInitialConnectionAndNeverPublishesLateReadiness() async {
        let backend = RuntimeFixtureBackend(RuntimeFixtureAPI())
        await backend.suspendStart()
        let model = AppModel(backend: backend, proxy: RuntimeFixtureProxy(), clock: RuntimeFixtureClock(),
                             network: RuntimeFixtureNetwork(), checkTunnel: {})
        let start = Task { await model.connect() }
        await waitUntil { await backend.startIsHeld() }
        let exit = Task { await model.shutdown() }
        await Task.yield()
        let earlyStops = await backend.stops
        XCTAssertEqual(earlyStops, 0)
        await backend.releaseStart()
        await start.value
        let completed = await exit.value
        XCTAssertTrue(completed); XCTAssertFalse(model.ready)
        let running = await backend.isRunning
        XCTAssertFalse(running)
    }
    func testShutdownDrainsSettingsCommandPostWriteObservation() async {
        let (model, api, backend, _, _, _) = await fixture()
        await api.holdStatus()
        let write = Task { try await model.settingsWrite { try await $0.saveRoute(id: nil, .object([:])) } }
        await waitUntil { await api.statusIsHeld() }
        let exit = Task { await model.shutdown() }
        await Task.yield()
        let earlyStops = await backend.stops
        XCTAssertEqual(earlyStops, 0)
        await api.releaseStatus()
        do { _ = try await write.value } catch { XCTFail("Unexpected settings failure: \(error)") }
        let completed = await exit.value
        XCTAssertTrue(completed)
        let running = await backend.isRunning
        XCTAssertFalse(running)
    }
    func testEmptyLogPollDoesNotRepublishUnchangedLogDocument() async {
        let (model, _, _, _, _, _) = await fixture()
        var publications = 0
        let observation = model.logState.$entries.dropFirst().sink { _ in publications += 1 }
        _ = try? await model.refresh(); await model.waitForObservations()
        XCTAssertNil(model.observationErrors["logs"])
        XCTAssertEqual(publications, 0)
        observation.cancel()
        _ = await model.shutdown()
    }
    func testShutdownDrainsCanceledMetadataBeforeStoppingOwnedBackend() async {
        let (model, api, backend, _, _, _) = await fixture()
        await api.holdRoutes()
        _ = try? await model.refresh()
        await waitUntil { await api.routesAreHeld() }
        let shutdown = Task { await model.shutdown() }
        await Task.yield()
        let stillRunning = await backend.isRunning
        XCTAssertTrue(stillRunning)
        await api.releaseRoutes()
        let stopped = await shutdown.value
        XCTAssertTrue(stopped)
        let running = await backend.isRunning
        XCTAssertFalse(running)
        XCTAssertNil(model.observationErrors["routes"])
    }
    func testFailedStatusReadSuspendsHealthChecksUntilNextSuccessfulPoll() async {
        let (model, api, _, _, clock, network) = await fixture()
        await api.enableDrain()
        model.toggleProxy(true)
        await settle(model)
        network.change?(true)
        clock.advance(4)
        await model.pollOnce()
        await settle(model)
        let before = await api.healthReads
        await api.fail(.status)
        clock.advance(3)
        await model.pollOnce()
        XCTAssertNotNil(model.observationErrors["runtime"])
        let during = await api.healthReads
        XCTAssertEqual(during, before)
        await api.recover(.status)
        clock.advance(3)
        await model.pollOnce()
        XCTAssertNil(model.observationErrors["runtime"])
        let after = await api.healthReads
        XCTAssertEqual(after, before + 1)
        _ = await model.shutdown()
    }

    func testMetadataAndRuntimeObservationFailuresDoNotDisconnectHealthyProxy() async {
        let (model, api, _, proxy, clock, _) = await fixture()
        model.toggleProxy(true); await settle(model)
        let before = await proxy.restores
        await api.fail(.routes)
        clock.advance(31); await model.pollOnce(); await model.waitForObservations()
        XCTAssertNotNil(model.observationErrors["routes"])
        XCTAssertEqual(model.desiredMode, .system)
        await api.fail(.status)
        await model.pollOnce()
        XCTAssertNotNil(model.observationErrors["runtime"])
        let after = await proxy.restores
        XCTAssertEqual(before, after); XCTAssertTrue(model.systemProxyEnabled)
        _ = await model.shutdown()
    }
    func testObservationFailureAfterSuccessfulEnableDoesNotUndoTheCommand() async {
        let (model, api, _, proxy, _, _) = await fixture()
        await api.fail(.status)
        model.toggleProxy(true); await settle(model)
        XCTAssertEqual(model.desiredMode, .system)
        XCTAssertTrue(model.systemProxyEnabled)
        let enabled = await proxy.isEnabled
        XCTAssertTrue(enabled); XCTAssertNotNil(model.observationErrors["runtime"])
        _ = await model.shutdown()
    }
    func testDeletingCurrentNodeReconcilesSystemProxyWithCommittedRemoval() async throws {
        for scenario in ["replacement", "last", "rejected"] {
            let (model, api, _, proxy, _, _) = await fixture()
            await api.selectFixture("first")
            await api.prepareDeletion(replacement: scenario == "replacement" ? "second" : nil)
            model.toggleProxy(true)
            await settle(model)
            let current = try XCTUnwrap(model.profiles.first(where: \.isCurrent))
            let before = await proxy.restores
            if scenario == "rejected" { await api.fail(.deletion) }
            model.deleteProfile(current)
            await settle(model)
            let restores = await proxy.restores
            let boundPort = await proxy.boundPort
            if scenario == "last" {
                XCTAssertEqual(model.desiredMode, .off)
                XCTAssertFalse(model.systemProxyEnabled)
                XCTAssertEqual(restores, before + 1)
                XCTAssertEqual(model.status?.coreRunning, false)
            } else {
                XCTAssertEqual(model.desiredMode, .system)
                XCTAssertTrue(model.systemProxyEnabled)
                XCTAssertEqual(restores, before)
                XCTAssertEqual(boundPort, scenario == "replacement" ? 10809 : 10808)
                XCTAssertEqual(model.status?.currentProfileId, scenario == "replacement" ? "second" : "first")
            }
            XCTAssertEqual(model.error != nil, scenario == "rejected")
            _ = await model.shutdown()
        }
    }

    func testDeletingLastServingTunnelNodeClearsTunIntent() async throws {
        let (model, api, _, _, _, _) = await fixture()
        await api.selectFixture("first")
        model.toggleTun(true)
        await settle(model)
        XCTAssertEqual(model.desiredMode, .tun)
        let current = try XCTUnwrap(model.profiles.first(where: \.isCurrent))
        model.deleteProfile(current)
        await settle(model)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.desiredMode, .off)
        let persistedTunIntent = await api.tunEnabled
        XCTAssertFalse(persistedTunIntent)
        _ = await model.shutdown()
    }

    func testOwnedBackendExitRestoresProxy() async {
        let (model, _, backend, proxy, _, _) = await fixture()
        model.toggleProxy(true); await settle(model)
        await backend.stop(); await model.pollOnce()
        XCTAssertFalse(model.ready); XCTAssertFalse(model.systemProxyEnabled)
        let enabled = await proxy.isEnabled; XCTAssertFalse(enabled)
        _ = await model.shutdown()
    }
    func testFaultedRequestedModeCanBeTurnedOff() async {
        let (model, api, _, _, _, _) = await fixture()
        model.toggleTun(true); await settle(model)
        await api.faultCore()
        _ = try? await model.refresh(); await model.waitForObservations()
        XCTAssertEqual(model.desiredMode, .tun)
        XCTAssertFalse(model.proxyRunning)
        model.toggleTun(false); await settle(model)
        XCTAssertEqual(model.desiredMode, .off)
        XCTAssertFalse(model.systemProxyEnabled)
        _ = await model.shutdown()
    }
    func testOldRuntimeResponseCannotOverwriteCompletedOffOperation() async {
        let (model, api, _, _, _, _) = await fixture()
        model.toggleProxy(true); await settle(model)
        await api.holdStatus()
        let old = Task { try? await model.refresh() }
        await waitUntil { await api.statusIsHeld() }
        model.toggleProxy(false); await settle(model)
        await api.releaseStatus(); _ = await old.value
        XCTAssertEqual(model.desiredMode, .off)
        XCTAssertFalse(model.status?.coreRunning ?? true)
        _ = await model.shutdown()
    }
}
