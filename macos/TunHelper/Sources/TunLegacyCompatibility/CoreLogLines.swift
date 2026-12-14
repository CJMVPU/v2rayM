import os
import Foundation

/// Pipe reads are arbitrary byte chunks, not log records. Keep UTF-8 bytes until LF.
public final class CoreLogLines: Sendable {
    private struct State {
        var pending = Data()
        var dropping = false
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    public init() {}
    public func append(_ bytes: Data, end: Bool = false) -> [String] {
        state.withLock { state in
            var lines: [String] = []
            for byte in bytes {
                if byte == 10 {
                    if !state.dropping {
                        if state.pending.last == 13 { state.pending.removeLast() }
                        if !state.pending.isEmpty { lines.append(String(decoding: state.pending, as: UTF8.self)) }
                    }
                    state.pending.removeAll(keepingCapacity: true); state.dropping = false
                } else if !state.dropping {
                    state.pending.append(byte)
                    if state.pending.count >= 16_384 {
                        lines.append(String(decoding: state.pending, as: UTF8.self) + "… [log entry truncated]")
                        state.pending.removeAll(keepingCapacity: true); state.dropping = true
                    }
                }
            }
            if end && !state.pending.isEmpty {
                lines.append(String(decoding: state.pending, as: UTF8.self)); state.pending.removeAll()
            }
            return lines
        }
    }
}
