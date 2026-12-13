import XCTest
@testable import V2rayMKit

private func encoded(_ value: Int, _ width: Int) -> Data {
    Data((0..<width).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
}

func rangeTable(_ rows: [UInt8], width: Int) -> Data {
    let stride = width + 4, count = rows.count / stride
    var directory = Data(), body = Data()
    for i in 0..<count {
        let start = i * stride
        let address = rows[start..<(start + width)]
        if i % 64 == 0 {
            directory.append(contentsOf: address)
            directory += encoded(body.count, 4)
        } else {
            let common = zip(address, rows[(start - stride)...]).prefix { $0 == $1 }.count
            body.append(UInt8(common * 16 + width - common - 1))
            body.append(contentsOf: address.dropFirst(common))
        }
        body.append(contentsOf: rows[(start + width + 1)..<(start + stride)])
    }
    var data = Data("V2MRNG03".utf8)
    data += encoded(count, 4) + encoded(width, 2) + encoded(64, 2)
    return data + directory + body
}

func encodePlaces(_ places: [IPLocation]) -> Data {
    var records = Data(), payload = Data()
    for place in places {
        for label in [place.country, place.city] {
            records += encoded(payload.count, 3)
            payload += encoded(label.utf8.count, 2) + Data(label.utf8)
        }
    }
    return Data("V2MLOC02".utf8) + encoded(places.count, 4) + encoded(6, 4) + records + payload
}

final class CityTableTests: XCTestCase {
    func testLazyUnicodeAndCountryFallback() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let places = [IPLocation(country: "CN", city: "上海"),
                      IPLocation(country: "XX", city: "")]
        try encodePlaces(places).write(to: url)
        let table = try CityTable(url: url)
        XCTAssertEqual(table.count, 2)
        XCTAssertEqual(table.place(at: 1)?.displayCity, "XX")
        for (i, place) in places.enumerated() { XCTAssertEqual(table.place(at: i), place) }
        XCTAssertNil(table.place(at: -1)); XCTAssertNil(table.place(at: 2))
    }
    func testCorruptHeadersRecordsAndLabelsFailClosed() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        for data in [Data(), Data("V2MLOC02".utf8), encodePlaces([IPLocation(city: "A")]).prefix(20)] {
            try data.write(to: url); XCTAssertThrowsError(try CityTable(url: url))
        }
        var data = encodePlaces([IPLocation(city: "A")])
        data[16] = 255
        try data.write(to: url); XCTAssertNil(try CityTable(url: url).place(at: 0))
        var malformed = encodePlaces([IPLocation(city: "A")])
        malformed[malformed.count - 1] = 255
        try malformed.write(to: url)
        XCTAssertNil(try CityTable(url: url).place(at: 0))
    }
    func testIPv6RangeLookupUsesTheSameOfflineTable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let address = IPCityDatabase.addressBytes("2606:4700::1111")!
        try rangeTable([], width: 4).write(to: root.appendingPathComponent("ipv4.bin"))
        let end = IPCityDatabase.addressBytes("2606:4700::1112")!
        try rangeTable(address + [0, 0, 0, 0] + end + [255, 255, 255, 255], width: 16).write(to: root.appendingPathComponent("ipv6.bin"))
        try encodePlaces([IPLocation(country: "US", city: "IPv6 fixture")])
            .write(to: root.appendingPathComponent("places.bin"))
        let db = try IPCityDatabase(directory: root)
        XCTAssertEqual(db.lookup("2606:4700::1111")?.city, "IPv6 fixture")
        XCTAssertNil(db.lookup("2606:4700::1112"))
    }
    func testIndependentBlockBoundariesAndCorruptOffsets() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        var rows: [UInt8] = []
        for i in 0...128 { rows += [1, 2, 3, UInt8(i), 0, 0, 0, UInt8(i)] }
        var file = rangeTable(rows, width: 4)
        try file.write(to: url)
        let ranges = try CityRanges(url: url, width: 4)
        for i in 0...128 { XCTAssertEqual(ranges.index(for: [1,2,3,UInt8(i)]), i) }
        file[20] = 255
        try file.write(to: url)
        XCTAssertNil(try CityRanges(url: url, width: 4).index(for: [1,2,3,1]))
        try file.prefix(25).write(to: url)
        XCTAssertThrowsError(try CityRanges(url: url, width: 4))
    }

    func testPackagedOfflineDatabase() throws {
        guard let app = ProcessInfo.processInfo.environment["V2RAYM_TEST_SIGNED_APP"] else {
            throw XCTSkip("Requires a signed product")
        }
        let root = URL(fileURLWithPath: app).appendingPathComponent("Contents/Resources/V2rayMNative_V2rayM.bundle/Contents/Resources/CityData")
        let db = try IPCityDatabase(directory: root)
        for ip in ["8.8.8.8", "2606:4700:4700::1111"] {
            XCTAssertFalse(try XCTUnwrap(db.lookup(ip)).displayCity.isEmpty)
        }
        XCTAssertNil(db.lookup("example.com"))
        XCTAssertNil(db.lookup("192.168.1.1"))
    }
}
