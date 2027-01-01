import XCTest
import Combine
@testable import V2rayM

@MainActor final class DashboardCardPresentationTests: XCTestCase {
    private let timing = DashboardCardTiming(outward: 0.06, inward: 0.06, settle: 0.03, stagger: 0.10)

    func testFreezingRestingCardDoesNotPublishIdenticalContent() {
        let card = DashboardCardPresentation(value: 42, idle: 0, active: true, ready: true, slot: 0)
        var publications = 0
        let observation = card.objectWillChange.sink { publications += 1 }
        defer { observation.cancel(); card.disappear() }
        for _ in 0..<20 { card.update(value: 42, idle: 0, active: true, ready: true, reduced: true) }
        XCTAssertEqual(publications, 0, "Freezing must not cause extra passes for unchanged front content")
        card.update(value: 43, idle: 0, active: true, ready: true, reduced: true)
        XCTAssertEqual(card.displayed, 43)
        XCTAssertEqual(publications, 1, "The latest value must still publish on catch-up")
    }

    func testWaitsForDataAndRetainsLastSnapshotUntilClosingFinishes() async throws {
        let card = DashboardCardPresentation(value: [Double](), idle: [], active: false, ready: false, slot: 0, timing: timing)
        card.update(value: [], idle: [], active: true, ready: false, reduced: false)
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertFalse(card.targetActive)
        XCTAssertEqual(card.angle, 0)
        XCTAssertTrue(card.displayed.isEmpty)

        card.update(value: [12.3], idle: [], active: true, ready: true, reduced: false)
        try await waitForPresentation { card.presentedActive && card.angle == 0 }
        XCTAssertTrue(card.presentedActive)
        XCTAssertEqual(card.displayed, [12.3])
        card.update(value: [45.6], idle: [], active: true, ready: true, reduced: false)
        XCTAssertEqual(card.displayed, [45.6])

        var retainedDuringReturn = false
        let observation = card.$angle.sink { angle in
            if angle > 180 {
                retainedDuringReturn = true
                XCTAssertTrue(card.presentedActive)
                XCTAssertEqual(card.displayed, [45.6], "Stopping must freeze the last live face through the return turn")
            }
        }
        defer { observation.cancel() }
        card.update(value: [], idle: [], active: false, ready: false, reduced: false)
        try await waitForPresentation { !card.presentedActive && card.angle == 0 }
        XCTAssertTrue(retainedDuringReturn)
        XCTAssertFalse(card.presentedActive)
        XCTAssertTrue(card.displayed.isEmpty)
        XCTAssertEqual(card.angle, 0)
    }

    func testRecentCardChangesContentOnlyWhileBackFacesViewer() async throws {
        let card = DashboardCardPresentation(value: [Int](), idle: [], active: false, ready: false,
            slot: 2, timing: timing, contentWhileHidden: true)
        defer { card.disappear() }

        var openOutwardKeptOld = false, openInwardUpdated = false
        let openObservation = card.$angle.sink { angle in
            if angle == 180 {
                XCTAssertTrue(card.displayed.isEmpty, "Keep the old front during the outward turn")
                openOutwardKeptOld = true
            } else if angle == 362 {
                XCTAssertEqual(card.displayed, [42])
                openInwardUpdated = true
            }
        }
        card.update(value: [42], idle: [], active: true, ready: true, reduced: false)
        XCTAssertTrue(card.displayed.isEmpty); XCTAssertFalse(card.presentedActive)
        try await waitForPresentation { card.presentedActive && card.displayed == [42] && card.angle == 0 }
        openObservation.cancel()
        XCTAssertTrue(openOutwardKeptOld)
        XCTAssertTrue(openInwardUpdated)

        var closeOutwardKeptOld = false, closeInwardCleared = false
        let closeObservation = card.$angle.sink { angle in
            if angle == 180 {
                XCTAssertEqual(card.displayed, [42], "Keep live front during the outward turn")
                closeOutwardKeptOld = true
            } else if angle == 362 {
                XCTAssertTrue(card.displayed.isEmpty, "Clear while the branded back hides the content area")
                closeInwardCleared = true
            }
        }
        defer { closeObservation.cancel() }
        card.update(value: [], idle: [], active: false, ready: false, reduced: false)
        XCTAssertEqual(card.displayed, [42])
        try await waitForPresentation { !card.presentedActive && card.displayed.isEmpty && card.angle == 0 }
        XCTAssertTrue(closeOutwardKeptOld)
        XCTAssertTrue(closeInwardCleared)
    }

    func testCardsStaggerInBothDirections() async throws {
        let cards = (0...2).map { DashboardCardPresentation(value: 0, idle: 0, active: false, ready: false, slot: $0, timing: timing) }
        defer { cards.forEach { $0.disappear() } }

        var openOrder: [Int] = []
        let openObservations = cards.enumerated().map { slot, card in
            card.$angle.sink { angle in
                if angle == 180 && !openOrder.contains(slot) {
                    openOrder.append(slot)
                }
            }
        }
        for card in cards { card.update(value: 42, idle: 0, active: true, ready: true, reduced: false) }
        try await waitForPresentation { cards.allSatisfy { $0.displayed == 42 && $0.presentedActive && $0.angle == 0 } }
        openObservations.forEach { $0.cancel() }
        XCTAssertEqual(openOrder, [0, 1, 2])

        var closeOrder: [Int] = []
        var keptLiveAtCloseStart = false
        let closeObservations = cards.enumerated().map { slot, card in
            card.$angle.sink { angle in
                if angle == 180 && !closeOrder.contains(slot) {
                    if slot == 0 { keptLiveAtCloseStart = cards.allSatisfy { $0.displayed == 42 } }
                    closeOrder.append(slot)
                }
            }
        }
        defer { closeObservations.forEach { $0.cancel() } }
        for card in cards { card.update(value: 0, idle: 0, active: false, ready: false, reduced: false) }
        try await waitForPresentation { cards.allSatisfy { $0.displayed == 0 && !$0.presentedActive && $0.angle == 0 } }
        XCTAssertTrue(keptLiveAtCloseStart)
        XCTAssertEqual(closeOrder, [0, 1, 2])
    }

    func testRapidStopRestartCannotRestoreOldData() async throws {
        let card = DashboardCardPresentation(value: "", idle: "", active: false, ready: false, slot: 1, timing: timing)
        defer { card.disappear() }
        var sawOld = false
        let oldObservation = card.$displayed.sink { if $0 == "old" { sawOld = true } }
        defer { oldObservation.cancel() }
        card.update(value: "old", idle: "", active: true, ready: true, reduced: false)
        card.update(value: "", idle: "", active: false, ready: false, reduced: false)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(sawOld)
        XCTAssertEqual(card.displayed, "")
        XCTAssertFalse(card.presentedActive)
        card.update(value: "first", idle: "", active: true, ready: true, reduced: false)
        try await waitForPresentation { card.displayed == "first" && card.presentedActive && card.angle == 0 }
        card.update(value: "", idle: "", active: false, ready: false, reduced: false)
        try await waitForPresentation { card.angle > 0 }
        card.update(value: "latest", idle: "", active: true, ready: true, reduced: false)
        try await waitForPresentation { card.displayed == "latest" && card.presentedActive && card.angle == 0 }
        XCTAssertEqual(card.displayed, "latest")
        XCTAssertTrue(card.presentedActive)
        XCTAssertEqual(card.angle, 0)
    }

    func testMissingSamplesDoNotRetriggerAndReduceMotionCancelsQueuedWork() async throws {
        let card = DashboardCardPresentation(value: 7, idle: 0, active: true, ready: true, slot: 2, timing: timing)
        card.update(value: 0, idle: 0, active: true, ready: false, reduced: false)
        XCTAssertTrue(card.targetActive, "Readiness gates startup, not normal sample expiration")
        XCTAssertEqual(card.angle, 0)
        card.update(value: 0, idle: 0, active: false, ready: false, reduced: false)
        card.update(value: 0, idle: 0, active: false, ready: false, reduced: true)
        XCTAssertFalse(card.presentedActive)
        XCTAssertEqual(card.displayed, 0)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertEqual(card.angle, 0)
        XCTAssertFalse(card.presentedActive)
        card.update(value: 9, idle: 0, active: true, ready: false, reduced: true)
        XCTAssertFalse(card.presentedActive)
        card.update(value: 9, idle: 0, active: true, ready: true, reduced: true)
        XCTAssertEqual(card.displayed, 9)
        XCTAssertTrue(card.presentedActive)
    }
}
