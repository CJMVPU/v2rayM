import SwiftUI
import AppKit

struct WindowTracker: NSViewRepresentable {
    let capture: (NSWindow) -> Void
    func makeNSView(context: Context) -> TrackingView { TrackingView(capture: capture) }
    func updateNSView(_ view: TrackingView, context: Context) {}
    final class TrackingView: NSView {
        let capture: (NSWindow) -> Void
        init(capture: @escaping (NSWindow) -> Void) { self.capture = capture; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window {
                capture(window)
                // SwiftUI finishes applying the scene's window style after attachment.
                DispatchQueue.main.async { [weak self] in self?.lockWindowSize() }
            }
        }
        override func layout() {
            super.layout()
            lockWindowSize()
        }
        private func lockWindowSize() {
            guard let window else { return }
            if window.appearance?.name != .darkAqua { window.appearance = NSAppearance(named: .darkAqua) }
            if window.isOpaque { window.isOpaque = false }
            if window.backgroundColor != .clear { window.backgroundColor = .clear }
            if !window.titlebarAppearsTransparent { window.titlebarAppearsTransparent = true }
            let size = NSSize(width: 860, height: 600)
            if window.styleMask.contains(.resizable) { window.styleMask.remove(.resizable) }
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                if let button = window.standardWindowButton(kind), !button.isHidden { button.isHidden = true }
            }
            if let zoom = window.standardWindowButton(.zoomButton), zoom.isEnabled { zoom.isEnabled = false }
            if window.collectionBehavior.contains(.fullScreenPrimary) { window.collectionBehavior.remove(.fullScreenPrimary) }
            if !window.collectionBehavior.contains(.fullScreenNone) { window.collectionBehavior.insert(.fullScreenNone) }
            if window.minSize != size { window.minSize = size }
            if window.maxSize != size { window.maxSize = size }
            if window.frame.size != size {
                DispatchQueue.main.async { [weak window] in
                    guard let window, window.frame.size != size else { return }
                    var frame = window.frame; frame.size = size
                    window.setFrame(frame, display: false)
                }
            }
        }
    }
}
