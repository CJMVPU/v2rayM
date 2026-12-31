import AppKit
import SwiftUI
import QuartzCore

/// Owns only graphics; it never polls data or starts a display link.
/// The window's early freeze also blocks stale SwiftUI updates in the same turn.
@MainActor class DashboardLayerView: NSView {
    override var isFlipped: Bool { true }
    private var observations: [NSObjectProtocol] = []
    private(set) var frozen = false
    override init(frame: NSRect) {
        super.init(frame: frame)
        // Own the layer tree explicitly: AppKit must not redraw a view backing
        // store when these independently cached layers move or rotate.
        let root = CALayer()
        root.isGeometryFlipped = true
        root.masksToBounds = false
        layer = root
        wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observations.forEach { NotificationCenter.default.removeObserver($0) }
        observations.removeAll()
        guard let window else { freeze(); return }
        for name in [Notification.Name.dashboardWillFreeze, .dashboardDidThaw] {
            observations.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if name == .dashboardWillFreeze { self?.freeze() }
                    else { self?.thaw() }
                }
            })
        }
        updateContentsScale()
        // SwiftUI can temporarily detach a representable while rebuilding the
        // dashboard. `freeze()` is called when it leaves its window; reattach
        // must release that lifecycle block or this layer will never render
        // again (including its display-link driven plot motion).
        if frozen { thaw() }
    }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); updateContentsScale() }
    private func updateContentsScale() {
        let scale = window?.backingScaleFactor ?? 2
        func apply(_ layer: CALayer) { layer.contentsScale = scale; layer.sublayers?.forEach(apply) }
        if let layer { apply(layer) }
    }
    func freeze() { frozen = true }
    func thaw() { frozen = false }
    func withoutActions(_ body: () -> Void) {
        CATransaction.begin(); CATransaction.setDisableActions(true); body(); CATransaction.commit()
    }
    isolated deinit { observations.forEach { NotificationCenter.default.removeObserver($0) } }
}

struct DashboardRing: View {
    let fraction: Double
    let color: Color
    var active = true
    let animate: Bool
    var paused = false
    var body: some View {
        Color.clear
            .background { RealitySurface(style: .init(shape: .ringTrack, color: NSColor(DashboardTheme.line), depth: 5, level: 16), attachesToSceneRoot: true) }
            .background {
                RealitySurface(style: .init(shape: .ring(fraction), color: NSColor(color),
                                            depth: 5, level: 20, animatesRing: animate, pausesRing: paused, ringActive: active), attachesToSceneRoot: true)
            }
    }
}
