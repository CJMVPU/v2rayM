/// Absolute offsets keep prefix eviction constant time. Compact the backing
/// slice occasionally so a long-lived reader cannot retain unbounded storage.
struct LineOffsets {
    private var values = ArraySlice<Int>()
    private var base = 0
    var count: Int { values.count }
    var isEmpty: Bool { values.isEmpty }
    subscript(_ index: Int) -> Int { values[values.startIndex + index] - base }
    mutating func append(_ value: Int) { values.append(value + base) }
    mutating func discard(_ lines: Int, characters: Int) {
        values.removeFirst(lines)
        base += characters
        if values.startIndex > max(1024, values.count) {
            values = ArraySlice(values.map { $0 - base })
            base = 0
        }
    }
}
