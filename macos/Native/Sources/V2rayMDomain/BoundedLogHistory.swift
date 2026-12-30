public protocol RetainedLogEntry {
    var id: String { get }
    var source: String { get }
    var message: String { get }
}

/// The physical slots wrap independently of the logical head visible to TextKit.
public struct BoundedLogHistory<Entry: RetainedLogEntry> {
    private var slots: [Entry?] = []
    private var weights: [Int] = []
    public private(set) var count = 0
    public private(set) var headOffset = 0
    private var ids = Set<String>()
    private var characters = 0
    private let maximumLines: Int
    private let maximumCharacters: Int

    public init(maximumLines: Int = 10_000, maximumCharacters: Int = 8_000_000) {
        self.maximumLines = max(1, maximumLines)
        self.maximumCharacters = max(1, maximumCharacters)
    }

    public var entries: [Entry] { latest(count) }

    public func latest(_ limit: Int) -> [Entry] {
        let size = min(count, max(0, limit))
        return ((count - size)..<count).compactMap { slots[(headOffset + $0) % maximumLines] }
    }

    private mutating func evict() {
        let index = headOffset % maximumLines
        if let entry = slots[index] {
            ids.remove(entry.id)
            characters -= weights[index]
            slots[index] = nil
            weights[index] = 0
        }
        headOffset += 1
        count -= 1
    }

    @discardableResult public mutating func append(_ incoming: [Entry]) -> Bool {
        var changed = false
        for entry in incoming where ids.insert(entry.id).inserted {
            changed = true
            if count == maximumLines { evict() }
            let index = (headOffset + count) % maximumLines
            let weight = entry.message.utf16.count + entry.source.utf16.count
            if index == slots.count {
                slots.append(entry)
                weights.append(weight)
            } else {
                slots[index] = entry
                weights[index] = weight
            }
            count += 1
            characters += weight
            while characters > maximumCharacters { evict() }
        }
        return changed
    }
}
