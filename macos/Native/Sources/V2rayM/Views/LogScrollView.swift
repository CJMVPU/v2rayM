import AppKit
import CoreText
import Foundation

/// User gestures interrupt tail animation before AppKit moves the viewport.
@MainActor final class LogScrollView: NSScrollView {
    let wheel = SmoothWheelScroll()
    var willScrollManually: (() -> Void)?
    var willLeaveWindow: (() -> Void)?
    var didEnterWindow: (() -> Void)?
    var visibilityChanged: (() -> Void)?
    private var visibilityObservers: [NSObjectProtocol] = []
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if window != nil && newWindow == nil { willLeaveWindow?() }
        super.viewWillMove(toWindow: newWindow)
    }
    override func scrollWheel(with event: NSEvent) {
        willScrollManually?()
        if !wheel.handle(event, in: self) { super.scrollWheel(with: event) }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        visibilityObservers.forEach(center.removeObserver)
        visibilityObservers.removeAll()
        guard let window else { wheel.cancel(); return }
        func observe(_ name: Notification.Name, _ object: AnyObject?) {
            visibilityObservers.append(center.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.visibilityChanged?() }
            })
        }
        observe(NSWindow.didChangeOcclusionStateNotification, window)
        observe(NSWindow.didMiniaturizeNotification, window)
        observe(NSWindow.didDeminiaturizeNotification, window)
        observe(NSApplication.didResignActiveNotification, NSApp)
        observe(NSApplication.didBecomeActiveNotification, NSApp)
        observe(NSApplication.didHideNotification, NSApp)
        observe(NSApplication.didUnhideNotification, NSApp)
        didEnterWindow?()
    }
    isolated deinit { visibilityObservers.forEach(NotificationCenter.default.removeObserver) }
}

/// Holds the full logical scroll extent while keeping the painted view viewport-sized
/// so 10,000+ log lines never exceed Core Animation's backing-store limits.
final class LogCanvas: NSView {
    private var measuredSize: CGSize = .zero
    override var isFlipped: Bool { true }

    func setDocumentSize(_ size: CGSize) {
        measuredSize = size
        setFrameSize(size)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let viewport = enclosingScrollView?.contentView.bounds.size ?? newSize
        super.setFrameSize(CGSize(width: max(viewport.width, measuredSize.width),
                                  height: max(viewport.height, measuredSize.height)))
    }
}

struct LogDisplayLine {
    let text: String
    let kind: LogKind
    /// Offset relative to `utf16Base` so prefix eviction is O(1) for surviving lines.
    let rawUTF16Start: Int
    /// Includes the trailing newline (`(text as NSString).length + 1`).
    let utf16Length: Int
    let width: CGFloat
}

/// Self-drawn virtualized read-only log view.
/// Renders only visible lines via CoreText on a fixed line-height grid, avoiding
/// TextKit 1 non-contiguous layout drift and macOS NSTextSelectionManager conflicts.
@MainActor public final class LogDocumentView: NSView, NSUserInterfaceValidations {
    private enum SelectionGranularity { case character, word, line }

    private struct LineCacheKey: Hashable {
        let text: String
        let kind: LogKind
        let dark: Bool
    }

    public var backgroundColor: NSColor = InterfacePalette.well { didSet { needsDisplay = true } }
    public var drawsBackground: Bool = true { didSet { needsDisplay = true } }
    public var textContainerInset: NSSize = NSSize(width: 12, height: 10)
    public let font: NSFont
    public let lineHeight: CGFloat

    private var lines = ArraySlice<LogDisplayLine>()
    private var utf16Base = 0
    private var totalUTF16Length = 0
    private var cachedString: String?
    private var selected = NSRange(location: 0, length: 0)
    private var anchorRange = NSRange(location: 0, length: 0)
    private var granularity: SelectionGranularity = .character
    private var lineCache: [(LineCacheKey, CTLine)] = []
    private var lineCacheIndex: [LineCacheKey: Int] = [:]
    private let baselineOffset: CGFloat

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { true }
    public override var mouseDownCanMoveWindow: Bool { false }

    public var lineCount: Int { lines.count }

    public var string: String {
        if let cachedString { return cachedString }
        var result = ""
        result.reserveCapacity(totalUTF16Length)
        for line in lines {
            result.append(line.text)
            result.append("\n")
        }
        cachedString = result
        return result
    }

    public var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [.string] }

    public init(font: NSFont, lineHeight: CGFloat) {
        self.font = font
        self.lineHeight = lineHeight
        let ascent = font.ascender
        let descent = -font.descender
        self.baselineOffset = floor((lineHeight - (ascent + descent)) / 2 + ascent)
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.textArea)
        setAccessibilityLabel("代理日志")
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    // MARK: - Content mutations

    func applyDelta(removedLines: Int, removedUTF16: Int, appended: [LogDisplayLine]) {
        if removedLines > 0 {
            let clamped = min(removedLines, lines.count)
            lines.removeFirst(clamped)
            utf16Base += removedUTF16
            if lines.startIndex > max(1024, lines.count) {
                let base = utf16Base
                lines = ArraySlice(lines.map {
                    LogDisplayLine(text: $0.text, kind: $0.kind,
                                   rawUTF16Start: $0.rawUTF16Start - base,
                                   utf16Length: $0.utf16Length, width: $0.width)
                })
                utf16Base = 0
            }
        }
        if !appended.isEmpty {
            let base = utf16Base
            lines.append(contentsOf: appended.map {
                LogDisplayLine(text: $0.text, kind: $0.kind,
                               rawUTF16Start: $0.rawUTF16Start + base,
                               utf16Length: $0.utf16Length, width: $0.width)
            })
        }
        if let last = lines.last {
            totalUTF16Length = (last.rawUTF16Start - utf16Base) + last.utf16Length
        } else {
            totalUTF16Length = 0
            utf16Base = 0
        }
        cachedString = nil
        if removedUTF16 > 0 {
            let start = max(0, selected.location - removedUTF16)
            let end = max(0, NSMaxRange(selected) - removedUTF16)
            selected = clampedRange(NSRange(location: start, length: end - start))
            let aStart = max(0, anchorRange.location - removedUTF16)
            let aEnd = max(0, NSMaxRange(anchorRange) - removedUTF16)
            anchorRange = clampedRange(NSRange(location: aStart, length: aEnd - aStart))
        } else {
            selected = clampedRange(selected)
            anchorRange = clampedRange(anchorRange)
        }
        needsDisplay = true
    }

    func replaceAll(with newLines: [LogDisplayLine]) {
        lines = ArraySlice(newLines)
        utf16Base = 0
        if let last = lines.last {
            totalUTF16Length = last.rawUTF16Start + last.utf16Length
        } else {
            totalUTF16Length = 0
        }
        cachedString = nil
        selected = clampedRange(selected)
        anchorRange = clampedRange(anchorRange)
        needsDisplay = true
    }

    // MARK: - Geometry & Inspection

    public func lineStart(at lineIndex: Int) -> Int {
        guard lineIndex >= 0, lineIndex < lines.count else { return totalUTF16Length }
        return lines[lines.startIndex + lineIndex].rawUTF16Start - utf16Base
    }

    public func lineIndex(forUTF16Location location: Int) -> Int {
        guard !lines.isEmpty else { return 0 }
        let clamped = max(0, min(location, max(0, totalUTF16Length - 1)))
        var low = 0, high = lines.count
        while low < high {
            let mid = (low + high) / 2
            let start = lines[lines.startIndex + mid].rawUTF16Start - utf16Base
            if start <= clamped { low = mid + 1 } else { high = mid }
        }
        return max(0, low - 1)
    }

    public func lineKind(atCharacterIndex location: Int) -> LogKind? {
        guard !lines.isEmpty, location >= 0, location < totalUTF16Length else { return nil }
        return lines[lines.startIndex + lineIndex(forUTF16Location: location)].kind
    }

    public func lineColor(atCharacterIndex location: Int) -> NSColor? {
        lineKind(atCharacterIndex: location)?.color
    }

    public func visibleText() -> String {
        guard !lines.isEmpty else { return "" }
        let range = visibleLineRange(for: bounds)
        guard !range.isEmpty else { return "" }
        var out = ""
        for idx in range {
            out.append(lines[lines.startIndex + idx].text)
            out.append("\n")
        }
        return out
    }

    private func visibleLineRange(for localRect: CGRect) -> Range<Int> {
        guard !lines.isEmpty else { return 0..<0 }
        let docMinY = frame.minY + localRect.minY - textContainerInset.height
        let docMaxY = frame.minY + localRect.maxY - textContainerInset.height
        let first = max(0, min(lines.count, Int(floor(docMinY / lineHeight))))
        let end = max(first, min(lines.count, Int(ceil(docMaxY / lineHeight))))
        return first..<end
    }

    // MARK: - CoreText Line Cache

    private func ctLine(for line: LogDisplayLine, dark: Bool) -> CTLine {
        let key = LineCacheKey(text: line.text, kind: line.kind, dark: dark)
        if let idx = lineCacheIndex[key] {
            return lineCache[idx].1
        }
        let color: NSColor
        if dark {
            var resolved = line.kind.color
            NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
                resolved = line.kind.color
            }
            color = resolved
        } else {
            var resolved = line.kind.color
            NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
                resolved = line.kind.color
            }
            color = resolved
        }
        let attributed = NSAttributedString(string: line.text, attributes: [.font: font, .foregroundColor: color])
        let built = CTLineCreateWithAttributedString(attributed)
        if lineCache.count >= 160 {
            lineCache.removeFirst(40)
            lineCacheIndex.removeAll(keepingCapacity: true)
            for (i, entry) in lineCache.enumerated() {
                lineCacheIndex[entry.0] = i
            }
        }
        lineCacheIndex[key] = lineCache.count
        lineCache.append((key, built))
        return built
    }

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    // MARK: - Drawing

    public override func draw(_ dirtyRect: NSRect) {
        if drawsBackground {
            backgroundColor.setFill()
            dirtyRect.fill()
        }
        guard !lines.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let range = visibleLineRange(for: dirtyRect)
        guard !range.isEmpty else { return }
        let dark = isDarkAppearance
        let textX = textContainerInset.width - frame.minX

        // Draw selection highlight behind visible lines.
        if selected.length > 0 {
            let selStart = selected.location
            let selEnd = NSMaxRange(selected)
            let firstSelLine = lineIndex(forUTF16Location: selStart)
            let lastSelLine = lineIndex(forUTF16Location: max(selStart, selEnd - 1))
            let overlapLow = max(range.lowerBound, firstSelLine)
            let overlapHigh = min(range.upperBound, lastSelLine + 1)
            if overlapLow < overlapHigh {
                let active = (window?.isKeyWindow == true && window?.firstResponder === self) || window == nil
                let highlight: NSColor = active ? .selectedTextBackgroundColor : .unemphasizedSelectedTextBackgroundColor
                highlight.setFill()
                for idx in overlapLow..<overlapHigh {
                    let line = lines[lines.startIndex + idx]
                    let start = line.rawUTF16Start - utf16Base
                    let textLen = line.utf16Length - 1
                    let localSelStart = max(0, selStart - start)
                    let localSelEnd = min(line.utf16Length, selEnd - start)
                    guard localSelEnd > localSelStart else { continue }
                    let ct = ctLine(for: line, dark: dark)
                    let x0 = textX + CTLineGetOffsetForStringIndex(ct, min(localSelStart, textLen), nil)
                    let x1: CGFloat
                    if localSelEnd > textLen {
                        x1 = max(bounds.maxX, textX + line.width + textContainerInset.width)
                    } else {
                        x1 = textX + CTLineGetOffsetForStringIndex(ct, localSelEnd, nil)
                    }
                    let rowY = textContainerInset.height + CGFloat(idx) * lineHeight - frame.minY
                    CGRect(x: x0, y: rowY, width: max(2, x1 - x0), height: lineHeight).fill()
                }
            }
        }

        // Draw text lines via CoreText with upright matrix on flipped coordinates.
        ctx.saveGState()
        ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        for idx in range {
            let line = lines[lines.startIndex + idx]
            guard !line.text.isEmpty else { continue }
            let ct = ctLine(for: line, dark: dark)
            let rowY = textContainerInset.height + CGFloat(idx) * lineHeight - frame.minY
            ctx.textPosition = CGPoint(x: textX, y: rowY + baselineOffset)
            CTLineDraw(ct, ctx)
        }
        ctx.restoreGState()
    }

    // MARK: - Selection & Hit-Testing

    public func selectedRange() -> NSRange { selected }

    public var selectedRanges: [NSValue] {
        get { [NSValue(range: selected)] }
        set {
            if let first = newValue.first?.rangeValue {
                setSelectedRange(first)
            } else {
                setSelectedRange(NSRange(location: 0, length: 0))
            }
        }
    }

    public func setSelectedRange(_ range: NSRange) {
        let clamped = clampedRange(range)
        guard clamped != selected else { return }
        selected = clamped
        needsDisplay = true
    }

    private func clampedRange(_ range: NSRange) -> NSRange {
        let loc = max(0, min(range.location, totalUTF16Length))
        let len = max(0, min(range.length, totalUTF16Length - loc))
        return NSRange(location: loc, length: len)
    }

    public func characterIndexForInsertion(at point: NSPoint) -> Int {
        guard !lines.isEmpty else { return 0 }
        let docY = frame.minY + point.y - textContainerInset.height
        if docY < 0 { return 0 }
        let idx = Int(floor(docY / lineHeight))
        if idx >= lines.count { return totalUTF16Length }
        let line = lines[lines.startIndex + idx]
        let start = line.rawUTF16Start - utf16Base
        let textLen = line.utf16Length - 1
        let localX = point.x - (textContainerInset.width - frame.minX)
        if localX <= 0 || textLen == 0 { return start }
        let ct = ctLine(for: line, dark: isDarkAppearance)
        let pos = CTLineGetStringIndexForPosition(ct, CGPoint(x: localX, y: 0))
        if pos == kCFNotFound { return start + textLen }
        return start + max(0, min(pos, textLen))
    }

    private func wordRange(at characterIndex: Int) -> NSRange {
        guard !lines.isEmpty, totalUTF16Length > 0 else { return NSRange(location: 0, length: 0) }
        let idx = lineIndex(forUTF16Location: characterIndex)
        let line = lines[lines.startIndex + idx]
        let start = line.rawUTF16Start - utf16Base
        let textLen = line.utf16Length - 1
        let offset = max(0, characterIndex - start)
        if textLen == 0 || offset >= textLen {
            return NSRange(location: start + textLen, length: min(1, totalUTF16Length - (start + textLen)))
        }
        let localRange = NSAttributedString(string: line.text).doubleClick(at: offset)
        return NSRange(location: start + localRange.location, length: localRange.length)
    }

    private func fullLineRange(at characterIndex: Int) -> NSRange {
        guard !lines.isEmpty, totalUTF16Length > 0 else { return NSRange(location: 0, length: 0) }
        let idx = lineIndex(forUTF16Location: characterIndex)
        let line = lines[lines.startIndex + idx]
        let start = line.rawUTF16Start - utf16Base
        return NSRange(location: start, length: line.utf16Length)
    }

    private func rangeForUnit(at characterIndex: Int, granularity: SelectionGranularity) -> NSRange {
        switch granularity {
        case .character: return NSRange(location: characterIndex, length: 0)
        case .word: return wordRange(at: characterIndex)
        case .line: return fullLineRange(at: characterIndex)
        }
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let local = convert(event.locationInWindow, from: nil)
        let hit = characterIndexForInsertion(at: local)
        if event.clickCount >= 3 {
            granularity = .line
            anchorRange = fullLineRange(at: hit)
            selected = anchorRange
        } else if event.clickCount == 2 {
            granularity = .word
            anchorRange = wordRange(at: hit)
            selected = anchorRange
        } else {
            granularity = .character
            if event.modifierFlags.contains(.shift) {
                let anchor = anchorRange.location
                let low = min(anchor, hit)
                let high = max(anchor, hit)
                selected = NSRange(location: low, length: high - low)
            } else {
                anchorRange = NSRange(location: hit, length: 0)
                selected = anchorRange
            }
        }
        needsDisplay = true
    }

    public override func mouseDragged(with event: NSEvent) {
        autoscroll(with: event)
        let local = convert(event.locationInWindow, from: nil)
        let hit = characterIndexForInsertion(at: local)
        let target = rangeForUnit(at: hit, granularity: granularity)
        let low = min(anchorRange.location, target.location)
        let high = max(NSMaxRange(anchorRange), NSMaxRange(target))
        selected = clampedRange(NSRange(location: low, length: high - low))
        needsDisplay = true
    }

    public override func resetCursorRects() {
        addCursorRect(bounds, cursor: .iBeam)
    }

    public override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    public override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return true
    }

    // MARK: - Clipboard & Menu Actions

    public func selectedSubstring() -> String {
        guard selected.length > 0, !lines.isEmpty else { return "" }
        let full = string as NSString
        let safe = NSIntersectionRange(selected, NSRange(location: 0, length: full.length))
        return safe.length > 0 ? full.substring(with: safe) : ""
    }

    public func writeSelection(to pasteboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        guard types.contains(.string), selected.length > 0 else { return false }
        let text = selectedSubstring()
        guard !text.isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }

    @objc public func copy(_ sender: Any?) {
        _ = writeSelection(to: .general, types: [.string])
    }

    @objc public override func selectAll(_ sender: Any?) {
        guard totalUTF16Length > 0 else { return }
        anchorRange = NSRange(location: 0, length: 0)
        selected = NSRange(location: 0, length: totalUTF16Length)
        needsDisplay = true
    }

    public func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) { return selected.length > 0 }
        if item.action == #selector(selectAll(_:)) { return totalUTF16Length > 0 }
        return false
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu(title: "日志")
        let copyItem = NSMenuItem(title: "复制", action: #selector(copy(_:)), keyEquivalent: "c")
        copyItem.target = self
        copyItem.isEnabled = selected.length > 0
        menu.addItem(copyItem)
        let selectAllItem = NSMenuItem(title: "全选", action: #selector(selectAll(_:)), keyEquivalent: "a")
        selectAllItem.target = self
        selectAllItem.isEnabled = totalUTF16Length > 0
        menu.addItem(selectAllItem)
        return menu
    }

    // MARK: - Accessibility

    public override func accessibilityValue() -> Any? { string }
    public override func accessibilityNumberOfCharacters() -> Int { totalUTF16Length }
    public override func accessibilitySelectedText() -> String? { selectedSubstring() }
    public override func accessibilitySelectedTextRange() -> NSRange { selected }
    public override func setAccessibilitySelectedTextRange(_ range: NSRange) { setSelectedRange(range) }
}
