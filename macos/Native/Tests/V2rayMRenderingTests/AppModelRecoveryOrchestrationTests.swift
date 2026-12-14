import XCTest
import Foundation
import Combine
import SwiftUI
import AppKit
@testable import V2rayMKit
@testable import V2rayM

extension AppModelOrchestrationTests {
    func testWakeDuringSpeedTestDefersWithoutRestart() async {
        let (model, api, _, _, clock, network) = await fixture()
        await api.enableDrain()
        model.toggleProxy(true)
        await settle(model)
        await api.setSpeedTesting(true)
        network.change?(true)
        network.sleep?(true)
        network.sleep?(false)
        clock.advance(4)
        await model.pollOnce()
        XCTAssertTrue(model.networkRecovery.active)
        let first = await api.restarts
        XCTAssertEqual(first, 0)
        await api.setSpeedTesting(false)
        clock.advance(4)
        await model.pollOnce()
        let final = await api.restarts, drains = await api.wakeDrains
        XCTAssertEqual(final, 0)
        XCTAssertEqual(drains, 1)
        XCTAssertFalse(model.networkRecovery.active)
        _ = await model.shutdown()
    }

    func testBackgroundWakeDefersUntilVisibleAndDrainsJustOnce() async {
        for notified in [true, false] {
            let (model, api, _, _, clock, network) = await fixture()
            await api.enableDrain()
            model.toggleProxy(true)
            await settle(model)
            network.change?(true)
            network.sleep?(true)
            network.displaysAsleep = true
            network.sleep?(false)
            clock.advance(15)
            await model.pollOnce()
            let pending = await api.wakeDrains
            XCTAssertEqual(pending, 0)
            XCTAssertTrue(model.sleeping)
            network.displaysAsleep = false
            if notified { network.resume?() }
            await model.pollOnce()
            XCTAssertFalse(model.sleeping)
            let early = await api.wakeDrains
            XCTAssertEqual(early, 0)
            clock.advance(4)
            await model.pollOnce()
            network.resume?()
            clock.advance(4)
            await model.pollOnce()
            let drains = await api.wakeDrains, restarts = await api.restarts
            XCTAssertEqual(drains, 1)
            XCTAssertEqual(restarts, 0)
            _ = await model.shutdown()
        }
    }

    func testSleepGapRecoversWhenBothWakeNotificationsAreMissing() async {
        let (model, api, _, _, clock, network) = await fixture()
        await api.enableDrain()
        model.toggleProxy(true)
        await settle(model)
        network.change?(true)
        network.sleep?(true)
        _ = model.sleepDetector.sample(continuous: ContinuousClock.now - .seconds(90),
                                       awake: SuspendingClock.now - .seconds(1))
        await model.pollOnce()
        XCTAssertFalse(model.sleeping)
        clock.advance(4)
        await model.pollOnce()
        let drains = await api.wakeDrains, restarts = await api.restarts
        XCTAssertEqual(drains, 1)
        XCTAssertEqual(restarts, 0)
        _ = await model.shutdown()
    }

    func testBackgroundWakeWithChangedPathWaitsForNetworkThenRebinds() async {
        let (model, api, _, _, clock, network) = await fixture()
        await api.enableDrain()
        model.toggleProxy(true)
        await settle(model)
        network.change?(true)
        network.sleep?(true)
        network.displaysAsleep = true
        network.sleep?(false)
        network.change?(false)
        network.displaysAsleep = false
        network.resume?()
        clock.advance(10)
        await model.pollOnce()
        let before = await api.restarts
        XCTAssertEqual(before, 0)
        network.change?(true)
        clock.advance(4)
        await model.pollOnce()
        let after = await api.restarts, drains = await api.wakeDrains
        XCTAssertEqual(after, 1)
        XCTAssertEqual(drains, 0)
        _ = await model.shutdown()
    }

    func testSamePathWakeDrainsWithoutRestartButPathChangeStillRebinds() async {
        let (model, api, _, _, clock, network) = await fixture()
        await api.enableDrain()
        model.toggleProxy(true); await settle(model)
        network.change?(true)
        network.sleep?(true); network.sleep?(false); network.resume?()
        clock.advance(4); await model.pollOnce()
        let drains = await api.wakeDrains, initial = await api.restarts
        XCTAssertEqual(drains, 1)
        XCTAssertEqual(initial, 0)
        XCTAssertFalse(model.networkRecovery.active)
        network.sleep?(true); network.change?(false); network.change?(true); network.sleep?(false)
        clock.advance(4); await model.pollOnce()
        let after = await api.restarts, total = await api.wakeDrains
        XCTAssertEqual(after, 1)
        XCTAssertEqual(total, 1)
        _ = await model.shutdown()
    }

    func testSleepDetectorIgnoresBusyThreadAndDetectsMissingWake() {
        var detector = NetworkSleepDetector()
        let continuous = ContinuousClock.now, awake = SuspendingClock.now
        XCTAssertFalse(detector.sample(continuous: continuous + .seconds(60), awake: awake + .seconds(60)))
        XCTAssertTrue(detector.sample(continuous: continuous + .seconds(150), awake: awake + .seconds(62)))
        XCTAssertFalse(detector.sample(continuous: continuous + .seconds(152), awake: awake + .seconds(64)))
    }

    func testWakeRecoveryWaitsForUpdatesAndDoesNotRepeatAcceptedTimedOutRestart() async {
        let (model, api, _, _, clock, network) = await fixture()
        model.toggleProxy(true); await settle(model)
        network.sleep?(true); network.sleep?(false)
        clock.advance(4)
        await api.setTasks(["core-update-Xray"])
        await model.pollOnce()
        let before = await api.restarts; XCTAssertEqual(before, 0)
        await api.setTasks([]); await api.loseNextRestartResponse()
        await model.pollOnce()
        XCTAssertTrue(model.networkRecovery.active)
        clock.advance(31); await model.pollOnce()
        let after = await api.restarts
        XCTAssertEqual(after, 1); XCTAssertFalse(model.networkRecovery.active)
        XCTAssertNil(model.error)
        XCTAssertEqual(MenuBarMode(model.displayStatus(at: clock.now())), .system)
        XCTAssertEqual(model.desiredMode, .system)
        _ = await model.shutdown()
    }
    func testLostTunLeaseRecoversWithoutWakeNotificationAndOffCancelsRetry() async {
        let (model, api, _, _, clock, _) = await fixture()
        model.toggleTun(true); await settle(model)
        await api.faultCore()
        await model.pollOnce()
        XCTAssertTrue(model.networkRecovery.active)
        XCTAssertEqual(model.desiredMode, .tun)
        clock.advance(4)
        await model.pollOnce()
        XCTAssertFalse(model.networkRecovery.active)
        XCTAssertTrue(model.tun?.isRunning == true)
        XCTAssertNil(model.error)

        await api.faultCore(); await model.pollOnce()
        XCTAssertTrue(model.networkRecovery.active)
        model.toggleTun(false); await settle(model)
        let starts = await api.starts
        clock.advance(31); await model.pollOnce()
        let after = await api.starts
        XCTAssertEqual(after, starts)
        XCTAssertEqual(model.desiredMode, .off)
        XCTAssertFalse(model.networkRecovery.active)
        XCTAssertNil(model.error)
        _ = await model.shutdown()
    }

    func testWakeRecoveryRetriesWhileHelperCleanupIsUnconfirmed() async {
        let (model, api, _, _, clock, network) = await fixture()
        model.toggleTun(true); await settle(model)
        network.sleep?(true); network.sleep?(false); clock.advance(4)
        await api.setRestartFailure(true)
        await model.pollOnce()
        XCTAssertTrue(model.networkRecovery.active)
        XCTAssertNil(model.error)
        let before = await api.restarts
        await model.pollOnce()
        let duringBackoff = await api.restarts
        XCTAssertEqual(before, duringBackoff)
        await api.setRestartFailure(false)
        clock.advance(31); await model.pollOnce()
        XCTAssertFalse(model.networkRecovery.active)
        XCTAssertTrue(model.tun?.isRunning == true)
        XCTAssertEqual(model.desiredMode, .tun)
        XCTAssertNil(model.error)
        _ = await model.shutdown()
    }
    func testFailedSwitchFromFaultedTunReconcilesTheOriginalIntent() async {
        let (model, api, _, _, clock, _) = await fixture()
        model.toggleTun(true); await settle(model)
        await api.faultCore(); _ = try? await model.refresh(); await model.waitForObservations()
        await api.failStartOnce()
        model.toggleProxy(true); await settle(model)
        XCTAssertEqual(model.desiredMode, .tun)
        let enabledAfterRollback = await api.tunEnabled
        XCTAssertFalse(enabledAfterRollback, "rollback selected off because no core was running")
        await model.pollOnce(); clock.advance(4); await model.pollOnce()
        XCTAssertFalse(model.networkRecovery.active)
        XCTAssertTrue(model.tun?.isRunning == true)
        XCTAssertFalse(model.systemProxyEnabled)
        _ = await model.shutdown()
    }
    func testDisplayResumeChecksHealthyModesWithoutRestarting() async {
        for mode in [ProxyMode.system, .tun] {
            let (model, api, _, _, clock, network) = await fixture()
            if mode == .system { model.toggleProxy(true) } else { model.toggleTun(true) }
            await settle(model)
            network.resume?()
            let generation = model.networkRecovery.generation
            network.resume?(); network.resume?()
            XCTAssertEqual(model.networkRecovery.generation, generation)
            clock.advance(4); await model.pollOnce()
            let restarts = await api.restarts
            XCTAssertEqual(restarts, 0)
            XCTAssertFalse(model.networkRecovery.active)
            XCTAssertEqual(model.displayStatus(at: clock.now()), mode == .system ? .system : .tun)
            _ = await model.shutdown()
        }
    }
    func testDisplayResumeRecoversFaultAndReleasesMissedSystemWakeGate() async {
        for missedSystemWake in [false, true] {
            let (model, api, _, _, clock, network) = await fixture()
            model.toggleTun(true); await settle(model)
            if missedSystemWake { network.sleep?(true) }
            await api.faultCore()
            network.resume?(); clock.advance(4); await model.pollOnce()
            XCTAssertFalse(model.networkRecovery.active)
            XCTAssertTrue(model.tun?.isRunning == true)
            let beforeDuplicate = await api.restarts
            if missedSystemWake { network.sleep?(false) }
            network.resume?(); clock.advance(4); await model.pollOnce()
            let afterDuplicate = await api.restarts
            XCTAssertEqual(beforeDuplicate, afterDuplicate)
            _ = await model.shutdown()
        }
    }
    func testResumeSignalsDoNotInvalidateAnInFlightWakeRestart() async {
        let (model, api, _, _, clock, network) = await fixture()
        model.toggleTun(true); await settle(model)
        network.sleep?(true); network.sleep?(false); clock.advance(4)
        await api.holdRestart()
        let recovery = Task { await model.pollOnce() }
        await waitUntil { await api.restartIsHeld() }
        let generation = model.networkRecovery.generation
        network.resume?(); network.sleep?(false); network.resume?()
        XCTAssertEqual(model.networkRecovery.generation, generation)
        await api.releaseRestart(); await recovery.value
        clock.advance(31); await model.pollOnce()
        let restarts = await api.restarts
        XCTAssertEqual(restarts, 1); XCTAssertFalse(model.networkRecovery.active)
        _ = await model.shutdown()
    }
    func testLaterSystemWakeStillRestartsWhenWillSleepWasNotDelivered() async {
        let (model, api, _, _, clock, network) = await fixture()
        model.toggleTun(true); await settle(model)
        network.sleep?(false); clock.advance(4); await model.pollOnce()
        let first = await api.restarts
        XCTAssertEqual(first, 1)
        clock.advance(60)
        network.sleep?(false); clock.advance(4); await model.pollOnce()
        let second = await api.restarts
        XCTAssertEqual(second, 2)
        XCTAssertFalse(model.networkRecovery.active)
        _ = await model.shutdown()
    }
    func testOffDuringModeReconciliationStopsTheLateStartedCore() async {
        let (model, api, _, _, clock, _) = await fixture()
        model.toggleTun(true); await settle(model)
        await api.faultCore(); _ = try? await model.refresh(); await model.waitForObservations()
        await api.failStartOnce(); model.toggleProxy(true); await settle(model)
        await model.pollOnce(); clock.advance(4)
        await api.holdStart()
        let recovery = Task { await model.pollOnce() }
        await waitUntil { await api.startIsHeld() }
        model.toggleTun(false)
        XCTAssertEqual(model.desiredMode, .off)
        await api.releaseStart(); await recovery.value; await settle(model)
        let running = await api.running, tunEnabled = await api.tunEnabled
        XCTAssertFalse(running); XCTAssertFalse(tunEnabled)
        XCTAssertFalse(model.networkRecovery.active)
        clock.advance(31); await model.pollOnce()
        let stillRunning = await api.running
        XCTAssertFalse(stillRunning)
        _ = await model.shutdown()
    }
    func testPhysicalNetworkChangeDuringRestartRequiresNewGenerationRecovery() async {
        let (model, api, _, _, clock, network) = await fixture()
        network.change?(true)
        model.toggleTun(true); await settle(model)
        network.sleep?(true); network.sleep?(false); clock.advance(4)
        await api.holdRestart()
        let recovery = Task { await model.pollOnce() }
        await waitUntil { await api.restartIsHeld() }
        network.change?(false); network.change?(true); network.resume?()
        await api.releaseRestart(); await recovery.value
        XCTAssertTrue(model.networkRecovery.active)
        clock.advance(4); await model.pollOnce()
        let restarts = await api.restarts
        XCTAssertEqual(restarts, 2); XCTAssertFalse(model.networkRecovery.active)
        _ = await model.shutdown()
    }
    func testOfflineRecoveryKeepsLocalObservationsAndCoalescesWifiFlapping() async {
        let (model, api, _, _, clock, network) = await fixture()
        network.change?(true)
        model.toggleTun(true); await settle(model)
        network.change?(false); network.resume?()
        let before = await api.statusReads
        clock.advance(31); await model.pollOnce(); await model.waitForObservations()
        let after = await api.statusReads, offlineRestarts = await api.restarts
        XCTAssertGreaterThan(after, before); XCTAssertEqual(offlineRestarts, 0)
        for _ in 0..<4 { network.change?(true); network.change?(false) }
        network.change?(true); network.resume?()
        await model.pollOnce()
        let earlyRestarts = await api.restarts
        XCTAssertEqual(earlyRestarts, 0)
        clock.advance(4); await model.pollOnce()
        let finalRestarts = await api.restarts
        XCTAssertEqual(finalRestarts, 1); XCTAssertFalse(model.networkRecovery.active)
        _ = await model.shutdown()
    }
    func testSystemProxyTakeoverStopsTheListenerAndRecoveryIntent() async {
        let (model, api, _, proxy, clock, _) = await fixture()
        model.toggleProxy(true); await settle(model)
        await proxy.takeOver()
        clock.advance(4); await model.pollOnce()
        let running = await api.running
        XCTAssertFalse(running)
        XCTAssertFalse(model.systemProxyEnabled)
        XCTAssertFalse(model.networkRecovery.active)
        XCTAssertEqual(model.error, ClientFailure("proxy_changed").localizedDescription)
        _ = await model.shutdown()
    }

    func testSystemRecoveryRebindsAChangedProxyPort() async {
        let (model, api, _, proxy, clock, network) = await fixture()
        model.toggleProxy(true); await settle(model)
        network.sleep?(true); network.sleep?(false)
        await api.changeProxyPort(20808)
        clock.advance(4); await model.pollOnce()
        let port = await proxy.boundPort
        XCTAssertEqual(port, 20808); XCTAssertFalse(model.networkRecovery.active)
        XCTAssertTrue(model.systemProxyEnabled)
        _ = await model.shutdown()
    }
    func testReattachingSystemProxyDoesNotSkipRequiredWakeRestart() async {
        let (model, api, _, _, clock, network) = await fixture()
        model.toggleProxy(true); await settle(model)
        model.systemProxyEnabled = false
        await api.reuseLiveCoreOnStart()
        network.sleep?(true); network.sleep?(false); clock.advance(4)
        await model.pollOnce()
        XCTAssertTrue(model.systemProxyEnabled)
        XCTAssertTrue(model.networkRecovery.active)
        XCTAssertTrue(model.networkRecovery.needsRestart)
        await model.pollOnce()
        let restarts = await api.restarts
        XCTAssertEqual(restarts, 1)
        XCTAssertFalse(model.networkRecovery.active)
        _ = await model.shutdown()
    }
    func testOffDuringRecoveryWaitsForAcceptedRestartThenStopsIt() async {
        let (model, api, _, proxy, clock, network) = await fixture()
        model.toggleProxy(true); await settle(model)
        network.sleep?(true); network.sleep?(false); clock.advance(4)
        await api.holdRestart()
        let recovery = Task { await model.pollOnce() }
        await waitUntil { await api.restartIsHeld() }
        XCTAssertTrue(model.canToggle(.system))
        model.toggleProxy(false)
        XCTAssertEqual(model.desiredMode, .off)
        XCTAssertFalse(model.networkRecovery.active)
        await api.releaseRestart(); await recovery.value; await settle(model)
        XCTAssertFalse(model.systemProxyEnabled)
        let running = await api.running, enabled = await proxy.isEnabled
        XCTAssertFalse(running); XCTAssertFalse(enabled)
        clock.advance(31); await model.pollOnce()
        let restarts = await api.restarts, freshReads = await api.freshTunReads
        XCTAssertEqual(restarts, 1); XCTAssertGreaterThan(freshReads, 0)
        _ = await model.shutdown()
    }
    func testShutdownWaitsForLateEnableThenRestoresBeforeCompleting() async {
        let (model, api, backend, proxy, _, _) = await fixture()
        await api.holdStart()
        model.toggleProxy(true)
        await waitUntil { await api.startIsHeld() }
        let exit = Task { await model.shutdown() }
        await Task.yield()
        await api.releaseStart()
        let completed = await exit.value
        XCTAssertTrue(completed); XCTAssertFalse(model.ready)
        XCTAssertEqual(model.desiredMode, .off)
        let enabled = await proxy.isEnabled, running = await backend.isRunning
        XCTAssertFalse(enabled); XCTAssertFalse(running)
        await model.waitForObservations()
        XCTAssertFalse(model.status?.coreRunning ?? true)
    }

    func testWifiReconnectPublishesMatchingHomeAndMenuStatesForBothModes() async {
        for mode in [ProxyMode.system, .tun] {
            let (model, api, _, _, clock, network) = await fixture()
            network.change?(true)
            if mode == .system { model.toggleProxy(true) } else { model.toggleTun(true) }
            await settle(model)
            network.change?(false)
            XCTAssertEqual(model.displayStatus(at: clock.now()), .recovering)
            XCTAssertEqual(MenuBarMode(model.displayStatus(at: clock.now())), .recovering)
            clock.advance(31); await model.pollOnce()
            let offlineRestarts = await api.restarts
            XCTAssertEqual(offlineRestarts, 0)
            network.change?(true)
            await model.pollOnce()
            let beforeDebounce = await api.restarts
            XCTAssertEqual(beforeDebounce, 0)
            clock.advance(4); await model.pollOnce(); await model.waitForObservations()
            XCTAssertFalse(model.networkRecovery.active)
            XCTAssertEqual(model.displayStatus(at: clock.now()), mode == .system ? .system : .tun)
            XCTAssertEqual(MenuBarMode(model.displayStatus(at: clock.now())), mode == .system ? .system : .tun)
            XCTAssertNil(model.error)
            _ = await model.shutdown()
        }
    }
    func testOffDuringDisconnectedWifiDoesNotNeedTunObservation() async {
        for mode in [ProxyMode.system, .tun] {
            let (model, api, _, _, clock, network) = await fixture()
            if mode == .system { model.toggleProxy(true) } else { model.toggleTun(true) }
            await settle(model)
            network.change?(false)
            await api.failTunObservation()
            if mode == .system { model.toggleProxy(false) } else { model.toggleTun(false) }
            await settle(model)
            XCTAssertEqual(model.desiredMode, .off)
            XCTAssertFalse(model.networkRecovery.active)
            let running = await api.running
            XCTAssertFalse(running); XCTAssertNil(model.error)
            network.change?(true); clock.advance(31); await model.pollOnce()
            let restarts = await api.restarts
            XCTAssertEqual(restarts, 0)
            XCTAssertEqual(MenuBarMode(model.displayStatus(at: clock.now())), .inactive)
            _ = await model.shutdown()
        }
    }
    func testPendingStopRetriesDuringBackgroundWakeWithoutReconnecting() async {
        for mode in [ProxyMode.system, .tun] {
            let (model, api, _, _, clock, network) = await fixture()
            await api.enableDrain()
            model.setProxyMode(mode)
            await settle(model)
            await api.failStops(with: [ClientFailure("operation_in_progress")])
            model.setProxyMode(.off)
            await settle(model)
            XCTAssertTrue(model.pendingDisconnect)
            network.sleep?(true)
            clock.advance(4)
            await model.pollOnce()
            let sleepingCalls = await api.stopCalls
            XCTAssertEqual(sleepingCalls, 1)
            network.displaysAsleep = true
            network.change?(false)
            network.sleep?(false)
            await model.pollOnce()
            await settle(model)
            let running = await api.running, calls = await api.stopCalls
            XCTAssertFalse(running || model.pendingDisconnect)
            XCTAssertEqual(calls, 2)
            XCTAssertEqual(model.desiredMode, .off)
            network.change?(true)
            network.displaysAsleep = false
            network.resume?()
            clock.advance(5)
            await model.pollOnce()
            let restarts = await api.restarts, drains = await api.wakeDrains
            XCTAssertEqual(restarts + drains, 0)
            _ = await model.shutdown()
        }
    }

    func testModeCardDoesNotWaitForFirstConnectionOrSpeedSample() async {
        for mode in [ProxyMode.system, .tun] {
            let (model, _, _, _, clock, _) = await fixture()
            model.setProxyMode(mode)
            await settle(model)
            var data = DashboardSnapshot(model: model, now: clock.now())
            data.status?.trafficEnabled = false
            XCTAssertTrue(data.connections.isEmpty)
            XCTAssertNil(data.rates)
            XCTAssertTrue(data.modeReady)
            let card = DashboardCardPresentation(value: data.state, idle: .stopped,
                active: data.status?.coreRunning == true, ready: data.modeReady, slot: 0)
            XCTAssertEqual(card.displayed, mode == .tun ? .tun : .system)
            data.status?.trafficEnabled = true
            XCTAssertNil(data.rates)
            XCTAssertTrue(data.modeReady)
            _ = await model.shutdown()
        }
    }

    func testStopContentionAndTimeoutKeepOffIntentAndNeverRestartOldMode() async {
        for mode in [ProxyMode.system, .tun] {
            let (model, api, _, proxy, clock, network) = await fixture()
            if mode == .system { model.toggleProxy(true) } else { model.toggleTun(true) }
            await settle(model)
            let starts = await api.starts
            network.sleep?(true); network.sleep?(false)
            await api.failStops(with: [ClientFailure("operation_in_progress"), URLError(.timedOut)])
            if mode == .system { model.toggleProxy(false) } else { model.toggleTun(false) }
            await settle(model)
            XCTAssertEqual(model.desiredMode, .off); XCTAssertNil(model.error)
            XCTAssertEqual(model.displayStatus(at: clock.now()), .changing)
            XCTAssertFalse(model.canToggle(.system)); XCTAssertFalse(model.canToggle(.tun))
            var mutationRan = false
            model.run { _ in mutationRan = true }; await model.waitForOperation()
            XCTAssertFalse(mutationRan)
            clock.advance(3); await model.pollOnce(); await settle(model)
            XCTAssertNil(model.error); XCTAssertEqual(model.desiredMode, .off)
            clock.advance(3); await model.pollOnce(); await settle(model)
            let afterStarts = await api.starts, restarts = await api.restarts
            let running = await api.running, enabled = await proxy.isEnabled
            XCTAssertEqual(afterStarts, starts); XCTAssertEqual(restarts, 0)
            XCTAssertFalse(running); XCTAssertFalse(enabled)
            XCTAssertEqual(model.displayStatus(at: clock.now()), .stopped)
            XCTAssertEqual(MenuBarMode(model.displayStatus(at: clock.now())), .inactive)
            XCTAssertNil(model.error); XCTAssertNil(model.observationErrors["disconnect"])
            _ = await model.shutdown()
        }
    }

    func testRecoveryRetriesCoreThatStopsAfterAcceptedRestart() async {
        let (model, api, _, _, clock, network) = await fixture()
        model.toggleProxy(true); await settle(model)
        network.sleep?(true); network.sleep?(false); clock.advance(4)
        await api.loseObservationAfterRestart()
        await model.pollOnce()
        XCTAssertTrue(model.networkRecovery.active); XCTAssertNil(model.error)
        await api.faultCore()
        clock.advance(31); await model.pollOnce()
        XCTAssertFalse(model.networkRecovery.active)
        XCTAssertEqual(model.displayStatus(at: clock.now()), .system)
        XCTAssertNil(model.error)
        _ = await model.shutdown()
    }

    func testOffWithLostObservationsDoesNotPublishOldRunningState() async {
        let (model, api, _, _, clock, network) = await fixture()
        model.toggleTun(true); await settle(model)
        network.change?(false)
        await api.fail(.status); await api.failTunObservation()
        model.toggleTun(false); await settle(model)
        XCTAssertEqual(model.desiredMode, .off)
        XCTAssertEqual(model.displayStatus(at: clock.now()), .stale)
        XCTAssertEqual(MenuBarMode(model.displayStatus(at: clock.now())), .attention)
        XCTAssertNil(model.error)
        await api.recover(.status); await model.pollOnce()
        XCTAssertEqual(model.displayStatus(at: clock.now()), .stopped)
        _ = await model.shutdown()
    }

}
