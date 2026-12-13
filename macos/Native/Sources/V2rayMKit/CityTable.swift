import Foundation

private extension Data {
    func integer(_ start: Int, _ width: Int) -> Int {
        var value = 0
        for i in start..<(start + width) { value = (value << 8) | Int(self[i]) }
        return value
    }
}

/// The six-byte records point into one shared, length-prefixed UTF-8 string pool.
struct CityTable: Sendable {
    private let bytes: Data
    let count: Int
    private let payload: Int

    init(url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count >= 16, data.prefix(8).elementsEqual("V2MLOC02".utf8),
              data.integer(12, 4) == 6 else { throw CocoaError(.fileReadCorruptFile) }
        count = data.integer(8, 4)
        payload = 16 + count * 6
        guard count <= 0xffffff, payload <= data.count else { throw CocoaError(.fileReadCorruptFile) }
        bytes = data
    }

    private func label(at field: Int) -> String? {
        let offset = payload + bytes.integer(field, 3)
        guard offset + 2 <= bytes.count else { return nil }
        let end = offset + 2 + bytes.integer(offset, 2)
        guard end <= bytes.count else { return nil }
        return String(data: bytes[(offset + 2)..<end], encoding: .utf8)
    }

    func place(at index: Int) -> IPLocation? {
        guard index >= 0, index < count else { return nil }
        let record = 16 + index * 6
        guard let country = label(at: record), let city = label(at: record + 3) else { return nil }
        return IPLocation(country: country, city: city)
    }
}

/// Binary search across independent blocks, then decode at most 63 changes.
/// All offsets are relative to the payload. A missing range has index 0xffffff.
struct CityRanges: Sendable {
    private let data: Data
    private let width, count, blocks, payload: Int
    private static let size = 64

    init(url: URL, width: Int) throws {
        let file = try Data(contentsOf: url, options: .mappedIfSafe)
        guard file.count >= 16, file.prefix(8).elementsEqual("V2MRNG03".utf8),
              [4, 16].contains(width), file.integer(12, 2) == width,
              file.integer(14, 2) == Self.size else { throw CocoaError(.fileReadCorruptFile) }
        count = file.integer(8, 4)
        blocks = (count + Self.size - 1) / Self.size
        payload = 16 + blocks * (width + 4)
        let deltas = count - blocks
        guard file.count >= payload + count * 3 + deltas * 2,
              file.count <= payload + count * 3 + deltas * (width + 1) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        data = file
        self.width = width
    }

    func index(for address: [UInt8]) -> Int? {
        guard address.count == width else { return nil }
        let stride = width + 4
        var low = 0, high = blocks
        while low < high {
            let mid = (low + high) / 2
            let offset = 16 + mid * stride
            if address.lexicographicallyPrecedes(data[offset..<(offset + width)]) { high = mid }
            else { low = mid + 1 }
        }
        guard low > 0 else { return nil }
        let block = low - 1, base = 16 + block * stride
        var current = Array(data[base..<(base + width)])
        var cursor = payload + data.integer(base + width, 4)
        let end = low == blocks ? data.count : payload + data.integer(base + stride + width, 4)
        guard end <= data.count, cursor + 3 <= end else { return nil }
        var id = data.integer(cursor, 3)
        cursor += 3
        for _ in 1..<min(Self.size, count - block * Self.size) {
            guard cursor < end else { return nil }
            let descriptor = Int(data[cursor])
            cursor += 1
            let prefix = descriptor >> 4, length = (descriptor & 15) + 1
            guard prefix + length <= width, cursor + length + 3 <= end,
                  data[cursor] > current[prefix] else { return nil }
            for i in prefix..<width {
                current[i] = i < prefix + length ? data[cursor + i - prefix] : 0
            }
            if address.lexicographicallyPrecedes(current) { break }
            cursor += length
            id = data.integer(cursor, 3)
            cursor += 3
        }
        return id == 0xffffff ? nil : id
    }
}
