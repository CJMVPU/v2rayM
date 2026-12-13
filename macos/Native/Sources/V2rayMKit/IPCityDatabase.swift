import Foundation
import Darwin

public struct IPLocation: Codable, Equatable, Sendable {
    public var country: String
    public var city: String
    public init(country: String = "", city: String) {
        self.country = country; self.city = city
    }
    public var displayCity: String {
        let name = city.replacingOccurrences(of: #"\([^)]*\)|（[^）]*）"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let names = ["losangeles": "洛杉矶", "shanghai": "上海", "tokyo": "东京", "singapore": "新加坡",
                     "hongkong": "香港", "sanjose": "圣何塞", "sanfrancisco": "旧金山", "seoul": "首尔",
                     "beijing": "北京", "taipei": "台北", "london": "伦敦", "frankfurtammain": "法兰克福"]
        let key = name.lowercased().filter { !$0.isWhitespace }
        return names[key] ?? (name.isEmpty ? country : name)
    }
}

public struct IPCityDatabase: Sendable {
    private let ipv4: CityRanges
    private let ipv6: CityRanges
    private let places: CityTable

    public init(directory: URL) throws {
        ipv4 = try CityRanges(url: directory.appendingPathComponent("ipv4.bin"), width: 4)
        ipv6 = try CityRanges(url: directory.appendingPathComponent("ipv6.bin"), width: 16)
        places = try CityTable(url: directory.appendingPathComponent("places.bin"))
    }

    public func lookup(_ ip: String) -> IPLocation? {
        guard let bytes = Self.addressBytes(ip), Self.isPublic(bytes) else { return nil }
        let ranges = bytes.count == 4 ? ipv4 : ipv6
        return ranges.index(for: bytes).flatMap(places.place)
    }

    public static func addressBytes(_ ip: String) -> [UInt8]? {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 { return withUnsafeBytes(of: v4) { Array($0) } }
        if inet_pton(AF_INET6, ip, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            if bytes.prefix(10).allSatisfy({ $0 == 0 }) && bytes[10] == 255 && bytes[11] == 255 { return Array(bytes.suffix(4)) }
            return bytes
        }
        return nil
    }
    public static func isPublic(_ b: [UInt8]) -> Bool {
        if b.count == 4 {
            return !(b[0] == 0 || b[0] == 10 || b[0] == 127 || b[0] >= 224
                || (b[0] == 169 && b[1] == 254) || (b[0] == 172 && (16...31).contains(b[1]))
                || (b[0] == 192 && b[1] == 168) || (b[0] == 100 && (64...127).contains(b[1]))
                || (b[0] == 198 && (18...19).contains(b[1])))
        }
        return b.count == 16 && (b[0] & 0xe0) == 0x20 // global unicast only
            && !(b[0...3] == [0x20, 0x01, 0x0d, 0xb8][...])
    }
}
