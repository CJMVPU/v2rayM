import XCTest
import Combine
import V2rayMKit
@testable import V2rayM

@MainActor final class ObservationIsolationTests: XCTestCase {
    func testTrafficAndFreshnessDoNotInvalidateRootButRuntimeChangesDo() throws {
        let model = AppModel()
        var changes = 0
        let subscription = model.objectWillChange.sink { changes += 1 }
        var state = try JSONDecoder().decode(RuntimeStatus.self, from: Data("""
        {"coreRunning":true,"xrayAvailable":true,"runtimeState":"running",
         "traffic":{"proxyUp":1,"proxyDown":2,"directUp":0,"directDown":0}}
        """.utf8))
        model.status = state
        XCTAssertEqual(changes, 1)
        state.traffic?.proxyUp = 20
        model.status = state
        model.lastStatusRefresh = Date()
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(model.telemetry.status?.traffic?.proxyUp, 20)
        state.runtimeState = "stopped"
        model.status = state
        XCTAssertEqual(changes, 2)
        withExtendedLifetime(subscription) {}
    }
    func testUnchangedTrendDoesNotPublishAgain() throws {
        let telemetry = RuntimeTelemetry()
        let state = try JSONDecoder().decode(RuntimeStatus.self, from: Data("""
        {"coreRunning":false,"xrayAvailable":true,"runtimeState":"stopped"}
        """.utf8))
        var changes = 0
        let subscription = telemetry.objectWillChange.sink { changes += 1 }
        telemetry.record(state, now: Date(timeIntervalSince1970: 1000))
        telemetry.record(state, now: Date(timeIntervalSince1970: 1002))
        XCTAssertEqual(changes, 1)
        withExtendedLifetime(subscription) {}
    }
    func testDraftRetainsHiddenFields() {
        var draft = ParameterSettingsDraft()
        draft.settings = .object(["unexposed": .string("keep"), "app": .object([:])])
        draft.settings["application"] = draft.settings["app"]
        draft.settings["application"]["enableStatistics"] = .bool(true)
        XCTAssertEqual(draft.settings["unexposed"], .string("keep"))
    }
    func testNoticesAndModuleUpdateErrorDoNotInvalidateRoot() {
        let model = AppModel()
        var rootChanges = 0, noticeChanges = 0, moduleChanges = 0
        let rootSub = model.objectWillChange.sink { rootChanges += 1 }
        let noticeSub = model.notices.objectWillChange.sink { noticeChanges += 1 }
        let moduleSub = model.moduleObservation.objectWillChange.sink { moduleChanges += 1 }
        model.message = "已保存"
        model.error = "端口占用"
        model.moduleUpdateError = "暂时无法读取更新进度"
        XCTAssertEqual(rootChanges, 0)
        XCTAssertEqual(noticeChanges, 2)
        XCTAssertEqual(moduleChanges, 1)
        XCTAssertEqual(model.notices.message, "已保存")
        XCTAssertEqual(model.notices.error, "端口占用")
        XCTAssertEqual(model.moduleObservation.error, "暂时无法读取更新进度")
        withExtendedLifetime((rootSub, noticeSub, moduleSub)) {}
    }

    func testProfileUpdatesDoNotInvalidateRootAppModel() throws {
        let model = AppModel()
        var rootChanges = 0, profileChanges = 0
        let rootSub = model.objectWillChange.sink { rootChanges += 1 }
        let profileSub = model.profileState.objectWillChange.sink { profileChanges += 1 }
        let sample = try JSONDecoder().decode(Profile.self, from: Data("""
        {"indexId":"p1","remarks":"Node","protocol":"vless","address":"example.com",
         "port":443,"network":"xhttp","coreType":"xray","delay":20,"isCurrent":true,"canTest":true}
        """.utf8))
        model.profiles = [sample]
        XCTAssertEqual(rootChanges, 0)
        XCTAssertEqual(profileChanges, 1)
        model.profiles = [sample]
        XCTAssertEqual(profileChanges, 1)
        withExtendedLifetime((rootSub, profileSub)) {}
    }
}
