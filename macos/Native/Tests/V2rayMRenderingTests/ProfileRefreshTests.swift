import XCTest
@testable import V2rayM
@testable import V2rayMKit

final class ProfileRefreshTests: XCTestCase {
    private func fixture(_ count: Int) throws -> ([Profile], [ProfileObservation]) {
        let json = #"{"indexId":"one","remarks":"Name","protocol":"socks","address":"host","port":1080,"network":"raw","coreType":"xray","delay":0,"isCurrent":false,"canTest":true}"#
        let template = try JSONDecoder().decode(Profile.self, from: Data(json.utf8))
        let rows = (0..<count).map { index in
            var row = template
            row.indexId = "id-\(index)"
            return row
        }
        return (rows, rows.map { ProfileObservation(indexId: $0.id, delay: 12, totalUp: 1, totalDown: 2) })
    }

    func testChangesSelectionReordersRemovalAndLateMetadataMatchFullJoin() throws {
        var (metadata, readings) = try fixture(4)
        var state = ProfileRefresh()
        XCTAssertNil(state.update(readings, selectedID: "id-1", in: []))
        var rows = state.reconcile(Array(metadata.prefix(3)), selectedID: "id-1")
        func apply(_ id: String?, changed: Bool = true) {
            let next = state.update(readings, selectedID: id, in: rows)
            XCTAssertEqual(next != nil, changed)
            rows = next ?? rows
            XCTAssertEqual(rows, ProfileObservation.applying(readings, to: rows, selectedID: id))
        }
        apply("id-1", changed: false)
        readings[3].delay = 400
        apply("id-1", changed: false)
        metadata.reverse()
        rows = state.reconcile(metadata, selectedID: "id-1")
        XCTAssertEqual(rows.first?.delay, 400)
        readings[0].totalUp = 71
        readings[1].totalDown = 4
        apply("id-3")
        readings.reverse()
        apply("id-3", changed: false)
        readings.removeFirst()
        apply(nil)
        XCTAssertEqual(rows.first?.delay, 0)
        readings.removeAll()
        apply("id-2")
        apply("id-2", changed: false)
    }

    func testSingleChangeInLargeCatalog() throws {
        let (metadata, initial) = try fixture(10_002)
        var readings = initial
        var state = ProfileRefresh()
        var rows = state.reconcile(metadata, selectedID: nil)
        rows = try XCTUnwrap(state.update(readings, selectedID: nil, in: rows))
        var baseline = rows
        var full = [Double](), incremental = [Double]()
        for i in 0..<25 {
            readings[i].totalUp += 1
            let start = ProcessInfo.processInfo.systemUptime
            let next = ProfileObservation.applying(readings, to: baseline, selectedID: nil)
            if baseline != next { baseline = next }
            let middle = ProcessInfo.processInfo.systemUptime
            if let updated = state.update(readings, selectedID: nil, in: rows) { rows = updated }
            let end = ProcessInfo.processInfo.systemUptime
            full.append((middle - start) * 1000)
            incremental.append((end - middle) * 1000)
            XCTAssertEqual(rows, baseline)
        }
        print("10002 profiles, one changed, median ms: full \(full.sorted()[12]), incremental \(incremental.sorted()[12])")
    }
}
