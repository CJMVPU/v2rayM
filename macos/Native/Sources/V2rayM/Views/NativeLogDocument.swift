import AppKit
import Combine
import Foundation
import V2rayMKit

/// Isolated footer telemetry so scroll-position transitions update only the footer
/// controls without re-evaluating the SwiftUI log console subtree.
@MainActor public final class LogFooterState: ObservableObject {
    @Published public var followingTail = true
    @Published public var shownCount = 0
    @Published public var totalCount = 0
}

@MainActor public final class NativeLogDocument {
    private let logScrollView: LogScrollView
    public var scrollView: NSScrollView { logScrollView }
    private let canvas = LogCanvas()
    public let textView: LogDocumentView
    public let footerState = LogFooterState()

    private struct TailAnimation {
        let started: TimeInterval
        let from: CGFloat
        let target: CGFloat
    }
    private let now: () -> TimeInterval
    private let reduceMotion: () -> Bool
    private let automaticallyTick: Bool
    private let canPresent: (NSWindow?) -> Bool
    private var deferredTail = false
    private var animation: TailAnimation?
    private var animationTimer: Timer?
    private var boundsObserver: NSObjectProtocol?
    private var adjustingViewport = false
    private var detachedPosition: (origin: CGPoint, atTail: Bool)?
    var isAnimatingTail: Bool { animation != nil }
    private var lastReportedTail = true
    private var pendingShownCount = 0
    private var pendingTotalCount = 0
    private var footerSyncQueued = false
    public var onFollowStateChanged: ((Bool) -> Void)?

    public var isFollowingTail: Bool {
        if let saved = detachedPosition { return saved.atTail }
        let clip = scrollView.contentView
        let docHeight = scrollView.documentView?.bounds.maxY ?? 0
        return deferredTail || isAnimatingTail || docHeight <= clip.bounds.height + 1 || clip.bounds.maxY >= docHeight - 2
    }

    public convenience init() {
        self.init(now: { ProcessInfo.processInfo.systemUptime },
                  reduceMotion: { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
                  canPresent: { window in
                      guard let window else { return false }
                      return NSApp.isActive && !NSApp.isHidden && window.isVisible && !window.isMiniaturized &&
                          window.occlusionState.contains(.visible)
                  })
    }

    init(now: @escaping () -> TimeInterval, reduceMotion: @escaping () -> Bool, automaticallyTick: Bool = true,
         canPresent: @escaping (NSWindow?) -> Bool = { _ in true }) {
        self.now = now; self.reduceMotion = reduceMotion; self.automaticallyTick = automaticallyTick
        self.canPresent = canPresent
        let font = NSFont(name: AppFont.postScriptName, size: 11) ?? .monospacedSystemFont(ofSize: 11, weight: .medium)
        self.font = font
        let lineHeight = ceil(NSLayoutManager().defaultLineHeight(for: font)) + 3
        self.lineHeight = lineHeight
        let scroll = LogScrollView()
        scroll.hasHorizontalScroller = false; scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true; scroll.borderType = .noBorder
        scroll.horizontalScrollElasticity = .allowed; scroll.verticalScrollElasticity = .allowed
        scroll.backgroundColor = InterfacePalette.well
        scroll.drawsBackground = true
        let view = LogDocumentView(font: font, lineHeight: lineHeight)
        view.backgroundColor = InterfacePalette.well
        view.drawsBackground = true
        textView = view
        canvas.addSubview(view)
        scroll.documentView = canvas
        logScrollView = scroll
        scroll.contentView.postsBoundsChangedNotifications = true
        scroll.visibilityChanged = { [weak self] in self?.reconcileVisibility() }
        scroll.willScrollManually = { [weak self] in self?.stopFollowingAnimation() }
        scroll.willLeaveWindow = { [weak self] in
            guard let self, self.detachedPosition == nil else { return }
            let clip = self.scrollView.contentView
            let atTail = self.deferredTail || self.isAnimatingTail || clip.bounds.maxY >= (self.scrollView.documentView?.bounds.maxY ?? 0) - 1
            self.detachedPosition = (clip.bounds.origin, atTail)
            self.stopFollowingAnimation()
        }
        scroll.didEnterWindow = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scrollView.window != nil else { return }
                guard let saved = self.detachedPosition else { self.reconcileVisibility(); return }
                self.scrollView.layoutSubtreeIfNeeded()
                let clip = self.scrollView.contentView
                let bottom = max(0, (self.scrollView.documentView?.frame.height ?? 0) - clip.bounds.height)
                self.moveViewport(y: saved.atTail ? bottom : saved.origin.y, x: saved.origin.x)
                self.textView.needsDisplay = true
                self.detachedPosition = nil
            }
        }
        boundsObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
            object: scroll.contentView, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.adjustingViewport else { return }
                    if self.lastOrigin != scroll.contentView.bounds.origin { self.stopFollowingAnimation() }
                    self.lastOrigin = scroll.contentView.bounds.origin
                    self.syncViewportFrame()
                    self.notifyFollowState()
                }
            }
    }

    isolated deinit {
        animationTimer?.invalidate()
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
    }

    private func scheduleFooterSync() {
        guard !footerSyncQueued else { return }
        footerSyncQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.footerSyncQueued = false
            let following = self.isFollowingTail
            if self.footerState.followingTail != following { self.footerState.followingTail = following }
            if self.footerState.shownCount != self.pendingShownCount { self.footerState.shownCount = self.pendingShownCount }
            if self.footerState.totalCount != self.pendingTotalCount { self.footerState.totalCount = self.pendingTotalCount }
        }
    }

    private func notifyFollowState() {
        scheduleFooterSync()
        let following = isFollowingTail
        guard following != lastReportedTail else { return }
        lastReportedTail = following
        onFollowStateChanged?(following)
    }

    public func scrollToTail() {
        stopFollowingAnimation()
        let clip = scrollView.contentView
        let bottom = max(0, canvas.frame.height - clip.bounds.height)
        moveViewport(y: bottom)
        notifyFollowState()
    }

    public func pauseFollowingAnimation() {
        guard isAnimatingTail else { return }
        stopFollowingAnimation()
        deferredTail = true
    }

    private func reconcileVisibility() {
        guard canPresent(scrollView.window) else { pauseFollowingAnimation(); return }
        if deferredTail, detachedPosition == nil {
            deferredTail = false
            moveViewport(y: max(0, canvas.frame.height - scrollView.contentView.bounds.height))
        }
    }

    public func stopFollowingAnimation() {
        deferredTail = false
        animationTimer?.invalidate(); animationTimer = nil; animation = nil
    }

    private func moveViewport(y: CGFloat, x: CGFloat? = nil) {
        let clip = scrollView.contentView
        let size = scrollView.documentView?.frame.size ?? .zero
        let wasAdjusting = adjustingViewport
        adjustingViewport = true
        defer { adjustingViewport = wasAdjusting }
        clip.scroll(to: NSPoint(x: min(max(0, x ?? clip.bounds.origin.x), max(0, size.width - clip.bounds.width)),
                                y: min(max(0, y), max(0, size.height - clip.bounds.height))))
        scrollView.reflectScrolledClipView(clip)
        lastOrigin = clip.bounds.origin
        syncViewportFrame()
    }

    private func followTail(to target: CGFloat) {
        guard canPresent(scrollView.window) else { deferredTail = true; return }
        let origin = scrollView.contentView.bounds.origin.y
        guard !reduceMotion(), target > origin + 0.5 else { moveViewport(y: target); return }
        animation = TailAnimation(started: now(), from: origin, target: target)
        guard automaticallyTick else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.advanceTailAnimation() }
        }
        animationTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// The single tween is retargeted from the displayed position on every append.
    /// A deterministic clock keeps cancellation and coalescing tests independent of wall time.
    func advanceTailAnimation() {
        guard let animation else { return }
        guard canPresent(scrollView.window) else { pauseFollowingAnimation(); return }
        let progress = min(1, max(0, (now() - animation.started) / 0.22))
        if reduceMotion() || progress >= 1 {
            stopFollowingAnimation(); moveViewport(y: animation.target)
        } else {
            let eased = 1 - pow(1 - progress, 3)
            moveViewport(y: animation.from + (animation.target - animation.from) * eased)
        }
    }

    let font: NSFont
    let lineHeight: CGFloat
    private struct Extent {
        let characters: Int
        let lines: Int
        let width: CGFloat
    }
    private var lastOrigin = CGPoint.zero
    public struct HistoryPosition: Equatable {
        public let epoch: UUID
        public let headOffset: Int
        public init(epoch: UUID, headOffset: Int) { self.epoch = epoch; self.headOffset = headOffset }
    }
    private var previousPosition: HistoryPosition?
    private var previous: [LogEntry] = []
    private var extents = ArraySlice<Extent>()
    private var maxLineWidth: CGFloat = 0
    private var totalUTF16 = 0
    private lazy var measureAttributes: [NSAttributedString.Key: Any] = [.font: font]
    private lazy var asciiAdvance: CGFloat? = font.isFixedPitch ? ("0" as NSString).size(withAttributes: measureAttributes).width : nil

    public func update(_ entries: [LogEntry], position: HistoryPosition? = nil, totalCount: Int? = nil) {
        let total = totalCount ?? entries.count
        if pendingShownCount != entries.count || pendingTotalCount != total {
            pendingShownCount = entries.count
            pendingTotalCount = total
            scheduleFooterSync()
        }

        let scroll = scrollView
        var removed = previous.count
        if let position, let old = previousPosition, position.epoch == old.epoch,
           position.headOffset >= old.headOffset {
            let candidate = min(previous.count, position.headOffset - old.headOffset)
            if entries.count >= previous.count - candidate {
                removed = candidate
                if removed == 0 && entries.count == previous.count { return }
            }
        } else {
            if previous == entries { previousPosition = position; return }
            if let first = entries.first, let index = previous.firstIndex(of: first) {
                let overlap = previous[index...]
                if entries.prefix(overlap.count).elementsEqual(overlap) { removed = index }
            }
        }
        let shared = previous.count - removed
        previousPosition = position
        let clip = scroll.contentView
        let origin = detachedPosition?.origin ?? clip.bounds.origin
        let initial = previous.isEmpty
        let followsTail = detachedPosition?.atTail ?? (initial || (!logScrollView.wheel.isMoving && (deferredTail || animation != nil || clip.bounds.maxY >= canvas.bounds.maxY - 1)))
        stopFollowingAnimation()
        let wasAdjusting = adjustingViewport
        adjustingViewport = true
        defer { adjustingViewport = wasAdjusting }

        let expired = extents.prefix(removed)
        let cut = expired.reduce(0) { $0 + $1.characters }
        let removedLines = expired.reduce(0) { $0 + $1.lines }
        let removedHeight = CGFloat(removedLines) * lineHeight
        let evictedMax = expired.contains { $0.width >= maxLineWidth && maxLineWidth > 0 }
        extents.removeFirst(removed)
        if extents.startIndex > max(1024, extents.count) { extents = ArraySlice(Array(extents)) }
        totalUTF16 -= cut
        if evictedMax { maxLineWidth = extents.lazy.map(\.width).max() ?? 0 }

        var appendedLines: [LogDisplayLine] = []
        let addedSlice = entries.dropFirst(shared)
        appendedLines.reserveCapacity(addedSlice.count)
        for entry in addedSlice {
            let message = entry.message.utf8.contains(13) ? entry.displayMessage : entry.message
            let kind = LogKind.classify(entry)
            if let asciiAdvance, message.utf8.allSatisfy({ $0 >= 0x20 && $0 <= 0x7e }) {
                let count = message.utf8.count
                let length = count + 1
                let width = CGFloat(count) * asciiAdvance
                appendedLines.append(LogDisplayLine(text: message, kind: kind, rawUTF16Start: totalUTF16, utf16Length: length, width: width))
                totalUTF16 += length
                extents.append(Extent(characters: length, lines: 1, width: width))
                if width > maxLineWidth { maxLineWidth = width }
            } else {
                let content = (message + "\n") as NSString
                var offset = 0, widest: CGFloat = 0, lineCount = 0
                while offset < content.length {
                    var next = 0, end = 0
                    content.getLineStart(nil, end: &next, contentsEnd: &end, for: NSRange(location: offset, length: 0))
                    let sub = content.substring(with: NSRange(location: offset, length: end - offset))
                    let width = (sub as NSString).size(withAttributes: measureAttributes).width
                    let lineUTF16 = (end - offset) + 1
                    appendedLines.append(LogDisplayLine(text: sub, kind: kind, rawUTF16Start: totalUTF16, utf16Length: lineUTF16, width: width))
                    totalUTF16 += lineUTF16
                    widest = max(widest, width)
                    lineCount += 1
                    offset = next
                }
                extents.append(Extent(characters: content.length, lines: lineCount, width: widest))
                if widest > maxLineWidth { maxLineWidth = widest }
            }
        }
        if shared == 0 && removed == previous.count {
            textView.replaceAll(with: appendedLines)
        } else {
            textView.applyDelta(removedLines: removedLines, removedUTF16: cut, appended: appendedLines)
        }
        previous = entries

        let inset = textView.textContainerInset
        let contentHeight = CGFloat(textView.lineCount) * lineHeight + inset.height * 2
        let contentWidth = ceil(maxLineWidth) + inset.width * 2
        canvas.setDocumentSize(NSSize(width: contentWidth, height: contentHeight))
        let size = canvas.frame.size
        if removedHeight > 0 { logScrollView.wheel.compensateForRemovedHeight(removedHeight) }
        let compensated = NSPoint(x: min(origin.x, max(0, size.width - clip.bounds.width)),
                                  y: min(max(0, origin.y - removedHeight), max(0, size.height - clip.bounds.height)))
        if detachedPosition != nil { detachedPosition = (compensated, followsTail) }
        clip.scroll(to: compensated)
        scroll.reflectScrolledClipView(clip)
        if followsTail {
            let bottom = max(0, size.height - clip.bounds.height)
            if initial { moveViewport(y: bottom) }
            else { followTail(to: bottom) }
        }
        lastOrigin = clip.bounds.origin
        syncViewportFrame()
        notifyFollowState()
    }

    private func syncViewportFrame() {
        let clip = scrollView.contentView
        if textView.frame != clip.bounds {
            textView.frame = clip.bounds
        }
        textView.needsDisplay = true
    }
}
