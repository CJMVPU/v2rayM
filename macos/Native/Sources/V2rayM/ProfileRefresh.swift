import V2rayMKit

/// Rebuild the ID index with the catalog, not on every statistics poll.
/// Only publish a new array when at least one visible row changes.
struct ProfileRefresh {
    private var positions = [String: Int]()
    private var previous: [ProfileObservation]?
    private var selection: String?

    mutating func reconcile(_ metadata: [Profile], selectedID: String?) -> [Profile] {
        positions = Dictionary(metadata.indices.map { (metadata[$0].id, $0) }, uniquingKeysWith: { _, last in last })
        selection = selectedID
        return previous.map { ProfileObservation.applying($0, to: metadata, selectedID: selectedID) } ?? metadata
    }

    mutating func update(_ readings: [ProfileObservation], selectedID: String?, in rows: [Profile]) -> [Profile]? {
        defer {
            previous = readings
            selection = selectedID
        }
        // An added, removed or reordered observation needs a complete join so
        // cleared counters reset and observations without metadata are retained.
        func fullRefresh() -> [Profile]? {
            let merged = ProfileObservation.applying(readings, to: rows, selectedID: selectedID)
            positions = Dictionary(merged.indices.map { (merged[$0].id, $0) }, uniquingKeysWith: { _, last in last })
            return merged == rows ? nil : merged
        }
        if positions.count != rows.count {
            positions = Dictionary(rows.indices.map { (rows[$0].id, $0) }, uniquingKeysWith: { _, last in last })
        }
        guard let previous, previous.count == readings.count else { return fullRefresh() }
        var updated = rows
        var changed = false
        for i in readings.indices where readings[i] != previous[i] {
            let value = readings[i]
            guard value.indexId == previous[i].indexId else { return fullRefresh() }
            guard let index = positions[value.indexId],
                  updated.indices.contains(index), updated[index].id == value.indexId else { return fullRefresh() }
            updated[index].delay = value.delay
            updated[index].totalUp = value.totalUp
            updated[index].totalDown = value.totalDown
            changed = true
        }
        if selection != selectedID {
            if let selection, let index = positions[selection] {
                guard updated.indices.contains(index), updated[index].id == selection else { return fullRefresh() }
                updated[index].isCurrent = false
                changed = true
            }
            if let selectedID, let index = positions[selectedID] {
                guard updated.indices.contains(index), updated[index].id == selectedID else { return fullRefresh() }
                updated[index].isCurrent = true
                changed = true
            }
        }
        return changed ? updated : nil
    }
}
