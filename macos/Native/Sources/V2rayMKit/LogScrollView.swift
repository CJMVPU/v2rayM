import AppKit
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

/// This view owns the logical extent only. A TextKit view covering 170,000
/// points can exceed the compositor's backing limits and leave an empty tile.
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

/// TextKit retains the complete selectable string. Moving its text-container
/// origin maps full-document glyph coordinates into a viewport-sized drawable.
final class LogTextView: NSTextView {
    override var textContainerOrigin: NSPoint {
        NSPoint(x: textContainerInset.width - frame.minX, y: textContainerInset.height - frame.minY)
    }
    override func characterIndexForInsertion(at point: NSPoint) -> Int {
        let origin = textContainerOrigin
        let logical = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        return (layoutManager as? LogLayoutManager)?.insertionIndex(at: logical) ?? super.characterIndexForInsertion(at: point)
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let manager = layoutManager, let container = textContainer else { return }
        if drawsBackground { backgroundColor.setFill(); dirtyRect.fill() }
        let origin = textContainerOrigin
        let logical = dirtyRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = manager.glyphRange(forBoundingRect: logical, in: container)
        manager.drawBackground(forGlyphRange: glyphs, at: origin)
        manager.drawGlyphs(forGlyphRange: glyphs, at: origin)
    }
}

/// Native TextKit estimates can scroll the clip view while materializing a
/// distant fragment. The document explicitly preserves its visual anchor.
@MainActor final class LogClipView: NSClipView {
    var preservingOrigin = false
    override func setBoundsOrigin(_ newOrigin: NSPoint) {
        if !preservingOrigin { super.setBoundsOrigin(newOrigin) }
    }
    override func scroll(to newOrigin: NSPoint) {
        if !preservingOrigin { super.scroll(to: newOrigin) }
    }
}
