/// A single pending destination survives the confirmation dialog. SwiftUI
/// may clear the presentation binding before it executes the discard action.
struct EditorExit<Destination> {
    private(set) var destination: Destination
    var confirming = false

    init(_ initial: Destination) { destination = initial }

    mutating func request(_ target: Destination, dirty: Bool, blocked: Bool) -> Bool {
        guard !blocked, !confirming else { return false }
        destination = target
        confirming = dirty
        return !dirty
    }
}

enum EditorDestination { case parent, page }
