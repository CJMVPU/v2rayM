import Combine
import AppKit
import SwiftUI
import RealityKit

/// Anchors follow AppKit layout and scroll clipping without publishing geometry
/// into SwiftUI state or introducing a second frame clock.
@MainActor final class RealitySurfaceAnchor: NSView {
    let surfaceID: UUID
    weak var owner: RealityWindowScene?
    var style = RealitySurfaceStyle()
    var drawing: Entity?
    var textureImage: CGImage? {
        didSet {
            guard oldValue !== textureImage else { return }
            guard let owner, owner.isRegistered(self) else { return }
            if let textureImage {
                owner.setFace(textureImage, for: surfaceID)
            } else {
                owner.clearFace(for: surfaceID)
            }
        }
    }
    private var observedClipIDs: [ObjectIdentifier] = []
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    init(id: UUID = UUID()) { surfaceID = id; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    func configure(scene: RealityWindowScene?, style: RealitySurfaceStyle) {
        let attached = owner !== scene
        if attached { detach(); owner = scene; scene?.register(self) }
        let previous = self.style
        let changed = previous != style || attached
        self.style = style
        guard changed else { return }
        synchronize()
        let geometryChanged = attached
            || previous.attachment != style.attachment
            || previous.visible != style.visible
            || previous.depth != style.depth
            || !style.shape.sharesGeometry(with: previous.shape)
        if geometryChanged { scene?.requestLayoutSync(recheckScrollAncestors: attached) }
    }
    override func layout() { super.layout(); synchronize() }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); synchronize() }
    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        synchronize()
    }
    private func observeScrollAncestors() {
        var clips: [NSClipView] = []
        var ancestor = superview
        while let view = ancestor {
            if let clip = view as? NSClipView { clips.append(clip) }
            ancestor = view.superview
        }
        let ids = clips.map(ObjectIdentifier.init)
        guard ids != observedClipIDs else { return }
        guard let owner else { return }
        owner.stopObservingScroll(for: self, clips: observedClipIDs)
        observedClipIDs = ids
        for clip in clips { owner.observeScroll(clip, for: self) }
    }
    func synchronize() {
        // SwiftUI can attach the anchor before its hosting ancestors enter a
        // scroll view. Discover again after layout/window attachment, and watch
        // every clip so nested horizontal controls also follow vertical scroll.
        observeScrollAncestors()
        synchronizeGeometry()
    }
    func synchronizeGeometry() {
        guard let owner, owner.isRegistered(self), let stage = owner.stage, window != nil, stage.window === window else { return }
        defer { if let drawing { owner.attachDrawing(drawing, to: surfaceID) } }
        if let point = style.facePoint, style.parentID != nil {
            let local = CGRect(x: point.x-bounds.width/2, y: point.y-bounds.height/2, width: bounds.width, height: bounds.height)
            owner.update(surfaceID, frame: local, visible: local, style: style)
            if let textureImage { owner.setFace(textureImage, for: surfaceID) }
            return
        }
        if let offset = style.rowOffset, style.parentID != nil {
            // Row anchors can live in a detached SwiftUI transform host during
            // a parent turn. Use the stack layout in card-local coordinates.
            let local = CGRect(x: -bounds.width / 2, y: style.rowVerticalShift + offset * (bounds.height + style.rowSpacing) - bounds.height / 2,
                               width: bounds.width, height: bounds.height)
            owner.update(surfaceID, frame: local, visible: local, style: style)
            if let textureImage { owner.setFace(textureImage, for: surfaceID) }
            return
        }
        let layout = style.layoutFrame.map { frame in
            if style.insidePage, let page = owner.nativePage { return page.convert(frame, to: stage) }
            return frame
        }
        let rect = layout ?? convert(bounds, to: stage)
        var visible = (layout ?? convert(visibleRect, to: stage)).intersection(stage.bounds)
        // The renderer already crops at the window edges. Keep the complete
        // mesh when a sliding page crosses either edge, including a wide ring.
        if (rect.minX < stage.bounds.minX || rect.maxX > stage.bounds.maxX), !visible.isEmpty {
            let left = visible.minX <= stage.bounds.minX ? min(rect.minX, visible.minX) : visible.minX
            let right = visible.maxX >= stage.bounds.maxX ? max(rect.maxX, visible.maxX) : visible.maxX
            visible = CGRect(x: left, y: visible.minY, width: right - left, height: visible.height)
        }
        owner.update(surfaceID, frame: rect, visible: visible, style: style)
        if let textureImage { owner.setFace(textureImage, for: surfaceID) }
    }
    func detach() {
        owner?.stopObservingScroll(for: self, clips: observedClipIDs)
        observedClipIDs.removeAll()
        if let owner, owner.isRegistered(self) { owner.remove(surfaceID) }
        owner = nil
    }
    isolated deinit { detach() }
}
