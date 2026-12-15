import AppKit
import SwiftUI

/// Circular controls share the small title-bar switch's 16-point thumb diameter.
struct WindowControlButtons: NSViewRepresentable {
    @Environment(\.realityScene) private var scene
    static let diameter: CGFloat = 16
    func makeNSView(context: Context) -> ControlsView { ControlsView() }
    func updateNSView(_ view: ControlsView, context: Context) {
        for button in view.subviews.compactMap({ $0 as? RoundButton }) {
            button.sceneOwner = scene
            button.updateSurface(animated: false)
        }
    }
    static func dismantleNSView(_ view: ControlsView, coordinator: ()) { view.detach() }

    final class ControlsView: NSView {
        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override init(frame: NSRect) {
            super.init(frame: frame)
            for role in [RoundButton.Role.close, .minimize] {
                let button = RoundButton(role: role)
                button.target = self
                button.action = role == .close ? #selector(closeWindow) : #selector(minimizeWindow)
                addSubview(button)
            }
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
        override func layout() {
            super.layout()
            for (index, button) in subviews.enumerated() {
                button.frame = NSRect(x: CGFloat(index) * 26, y: (bounds.height - 24) / 2, width: 24, height: 24)
            }
        }
        func detach() {
            subviews.compactMap { $0 as? RoundButton }.forEach { $0.detach() }
        }
        @objc private func closeWindow() {
            WindowMinimizeCoordinator.shared.cancel(for: window)
            window?.performClose(nil)
        }
        @objc private func minimizeWindow() {
            guard let window else { return }
            subviews.compactMap { $0 as? RoundButton }.forEach { $0.settleHover() }
            WindowMinimizeCoordinator.shared.request(window)
        }
    }

    final class RoundButton: NSButton {
        enum Role { case close, minimize }
        weak var sceneOwner: RealityWindowScene?
        private let surface = RealitySurfaceAnchor()
        private let mark = RealitySurfaceAnchor()
        private let role: Role
        private var hovered = false
        private var pressed = false
        private var hoverTracking: NSTrackingArea?
        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        private var highlightColor: NSColor {
            NSColor(role == .close ? DashboardTheme.error : DashboardTheme.warning)
        }
        init(role: Role) {
            self.role = role
            super.init(frame: .zero)
            addSubview(surface); addSubview(mark)
            title = ""
            isBordered = false
            setButtonType(.momentaryChange)
            setAccessibilityLabel(role == .close ? "关闭窗口" : "最小化窗口")
            toolTip = role == .close ? "关闭窗口" : "最小化窗口"
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
        override func layout() {
            super.layout()
            surface.frame = NSRect(x: bounds.midX - diameter / 2, y: bounds.midY - diameter / 2, width: diameter, height: diameter)
            mark.frame = NSRect(x: bounds.midX - 3.5, y: bounds.midY - 3.5, width: 7, height: 7)
            updateSurface(animated: false)
        }
        func detach() {
            hovered = false
            pressed = false
            surface.detach()
            mark.detach()
        }
        func updateSurface(animated: Bool) {
            surface.configure(scene: sceneOwner, style: .init(shape: .disc, color: NSColor(DashboardTheme.graphite),
                                                              depth: 4, level: 90, enabled: isEnabled))
            mark.configure(scene: sceneOwner, style: .init(shape: .glyph(role == .close ? .close : .minimize),
                                                           color: NSColor(white: 0.09, alpha: 1), depth: 0.8, level: 93, visible: false))
            let target: Float = isEnabled ? (pressed || hovered ? 1 : 0) : 0
            let allowAnimation = animated && isEnabled && !pressed && window != nil
                && !(window.map { WindowMinimizeCoordinator.shared.isPreparing($0) } ?? false)
                && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            sceneOwner?.setControlHover(surface.surfaceID, markID: mark.surfaceID,
                                        highlight: highlightColor, target: target,
                                        enabled: isEnabled, animated: allowAnimation)
        }
        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let hoverTracking { removeTrackingArea(hoverTracking) }
            let area = NSTrackingArea(rect: bounds, options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect], owner: self)
            addTrackingArea(area); hoverTracking = area
            updateHoverFromPointer()
        }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateTrackingAreas()
            if window == nil {
                detach()
            } else {
                updateSurface(animated: false)
            }
        }
        func settleHover() {
            hovered = false
            pressed = false
            updateSurface(animated: false)
        }
        private func setHovered(_ value: Bool) {
            guard hovered != value else { return }
            hovered = value
            updateSurface(animated: true)
        }
        private func updateHoverFromPointer() {
            let inside = window.map { bounds.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
            setHovered(inside)
        }
        override var isEnabled: Bool { didSet { updateSurface(animated: false) } }
        override func highlight(_ flag: Bool) {
            super.highlight(flag)
            guard pressed != flag else { return }
            pressed = flag
            updateSurface(animated: false)
        }
        override func mouseMoved(with event: NSEvent) { updateHoverFromPointer() }
        override func mouseEntered(with event: NSEvent) { setHovered(true) }
        override func mouseExited(with event: NSEvent) { setHovered(false) }
        override func draw(_ dirtyRect: NSRect) {}
    }
}
