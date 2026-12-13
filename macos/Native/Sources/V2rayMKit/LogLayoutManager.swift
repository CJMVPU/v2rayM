import AppKit

/// Unwrapped log lines have a known height. TextKit's estimates for skipped
/// paragraphs would otherwise move distant fragments when the user jumps.
final class LogLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    var lineStarts = LineOffsets()
    var lineHeight: CGFloat = 1
    private var prepared: Range<Int>?

    override init() {
        super.init()
        delegate = self
        allowsNonContiguousLayout = true
        backgroundLayoutEnabled = false
    }
    required init?(coder: NSCoder) { fatalError("LogLayoutManager requires programmatic initialization") }

    func layoutManager(_ layoutManager: NSLayoutManager, shouldSetLineFragmentRect rect: UnsafeMutablePointer<NSRect>,
                       lineFragmentUsedRect used: UnsafeMutablePointer<NSRect>, baselineOffset: UnsafeMutablePointer<CGFloat>,
                       in container: NSTextContainer, forGlyphRange range: NSRange) -> Bool {
        let y = CGFloat(lineIndex(forGlyph: range.location)) * lineHeight
        rect.pointee.origin.y = y
        used.pointee.origin.y = y
        return true
    }

    private func lineIndex(forGlyph glyph: Int) -> Int {
        let character = characterIndexForGlyph(at: glyph)
        var low = 0, high = lineStarts.count
        while low < high {
            let middle = (low + high) / 2
            if lineStarts[middle] <= character { low = middle + 1 } else { high = middle }
        }
        return max(0, low - 1)
    }

    override func lineFragmentRect(forGlyphAt glyphIndex: Int, effectiveRange effectiveGlyphRange: NSRangePointer?) -> NSRect {
        // A geometry query about an offscreen selection must not typeset the
        // gap and cause AppKit to scroll the reader back to the insertion point.
        if let prepared, let storage = textStorage, let container = textContainers.first, !lineStarts.isEmpty {
            let index = lineIndex(forGlyph: glyphIndex)
            if !prepared.contains(index) {
                if let effectiveGlyphRange {
                    let start = lineStarts[index]
                    let end = index + 1 < lineStarts.count ? lineStarts[index + 1] : storage.length
                    effectiveGlyphRange.pointee = glyphRange(forCharacterRange: NSRange(location: start, length: end - start),
                                                              actualCharacterRange: nil)
                }
                return NSRect(x: 0, y: CGFloat(index) * lineHeight, width: container.size.width, height: lineHeight)
            }
        }
        return super.lineFragmentRect(forGlyphAt: glyphIndex, effectiveRange: effectiveGlyphRange)
    }

    // TextKit's spatial index is estimated for unlaid paragraphs. It can
    // return an empty range for a perfectly valid scrolled viewport even
    // after those individual line fragments have been placed on our grid.
    private func indexedGlyphs(in bounds: CGRect) -> NSRange? {
        guard !lineStarts.isEmpty, bounds.minY.isFinite, bounds.maxY.isFinite, let storage = textStorage else { return nil }
        let top = max(0, min(CGFloat(lineStarts.count), floor(bounds.minY / lineHeight)))
        let bottom = max(top, min(CGFloat(lineStarts.count), ceil(bounds.maxY / lineHeight)))
        let first = Int(top), end = Int(bottom)
        guard first < end else { return NSRange(location: 0, length: 0) }
        let start = lineStarts[first]
        let limit = end < lineStarts.count ? lineStarts[end] : storage.length
        guard start <= limit, limit <= storage.length else { return nil }
        return glyphRange(forCharacterRange: NSRange(location: start, length: limit - start), actualCharacterRange: nil)
    }

    override func glyphRange(forBoundingRect bounds: NSRect, in container: NSTextContainer) -> NSRange {
        indexedGlyphs(in: bounds) ?? super.glyphRange(forBoundingRect: bounds, in: container)
    }

    override func glyphRange(forBoundingRectWithoutAdditionalLayout bounds: NSRect, in container: NSTextContainer) -> NSRange {
        indexedGlyphs(in: bounds) ?? super.glyphRange(forBoundingRectWithoutAdditionalLayout: bounds, in: container)
    }

    func insertionIndex(at point: NSPoint) -> Int? {
        guard let storage = textStorage, !lineStarts.isEmpty else { return nil }
        guard point.y >= 0 else { return 0 }
        guard point.y < CGFloat(lineStarts.count) * lineHeight else { return storage.length }
        let first = lineStarts[Int(floor(point.y / lineHeight))]
        guard first < storage.length else { return storage.length }
        // TextKit supplies the grapheme boundaries and display order. Its
        // estimated vertical index for unlaid paragraphs cannot locate this line.
        let count = getLineFragmentInsertionPoints(forCharacterAt: first, alternatePositions: false, inDisplayOrder: true,
                                                   positions: nil, characterIndexes: nil)
        guard count > 0 else { return first }
        var positions = [CGFloat](repeating: 0, count: count)
        var characters = [Int](repeating: 0, count: count)
        getLineFragmentInsertionPoints(forCharacterAt: first, alternatePositions: false, inDisplayOrder: true,
                                       positions: &positions, characterIndexes: &characters)
        let nearest = positions.indices.min { abs(positions[$0] - point.x) < abs(positions[$1] - point.x) }!
        return characters[nearest]
    }

    func resetViewport() { prepared = nil }

    func prepareViewport(_ bounds: CGRect, inset: CGFloat) {
        guard !lineStarts.isEmpty, let storage = textStorage else { return }
        let first = max(0, min(lineStarts.count - 1, Int(floor((bounds.minY - inset) / lineHeight))))
        let end = min(lineStarts.count, max(first + 1, Int(ceil((bounds.maxY - inset) / lineHeight))))
        if let prepared, prepared.lowerBound <= first, prepared.upperBound >= end { return }
        // Keep one screenful on each side for smooth wheel scrolling. Dropping
        // the old fragments prevents TextKit from shifting them when filling a gap.
        let margin = max(2, end - first)
        let lines = max(0, first - margin)..<min(lineStarts.count, end + margin)
        prepared = lines
        let start = lineStarts[lines.lowerBound]
        let limit = lines.upperBound < lineStarts.count ? lineStarts[lines.upperBound] : storage.length
        let range = NSRange(location: start, length: limit - start)
        invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
        ensureLayout(forCharacterRange: range)
        // While filling an isolated range AppKit may rebase a whole run of
        // fragments after the typesetter returns, especially with long lines.
        // Place the realized fragments on the same grid used by the clip view.
        for index in lines {
            let glyph = glyphIndexForCharacter(at: lineStarts[index])
            var range = NSRange()
            var rect = lineFragmentRect(forGlyphAt: glyph, effectiveRange: &range)
            let y = CGFloat(index) * lineHeight
            guard rect.minY != y else { continue }
            var used = lineFragmentUsedRect(forGlyphAt: glyph, effectiveRange: nil)
            rect.origin.y = y
            used.origin.y = y
            setLineFragmentRect(rect, forGlyphRange: range, usedRect: used)
        }
    }
}
