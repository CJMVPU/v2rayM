import Combine
import AppKit
import SwiftUI
import RealityKit

struct RealityStage: NSViewRepresentable {
    let scene: RealityWindowScene
    let preparesDashboard: Bool
    func makeNSView(context: Context) -> RealityStageView { RealityStageView(owner: scene, preparesDashboard: preparesDashboard) }
    func updateNSView(_ view: RealityStageView, context: Context) { view.synchronize() }
    static func dismantleNSView(_ view: RealityStageView, coordinator: ()) { view.stop() }
}

@MainActor final class RealityStageView: NSView {
    let renderer = ARView(frame: .zero)
    let owner: RealityWindowScene
    private let frozenImage = NSImageView()
    private var suspensionGeneration = 0
    var suspended = false
    private var initialDashboard: InitialDashboardPresentation?
    private var freezeAfterFirstFrame = false
    var awaitingFirstFrameFreeze: Bool { freezeAfterFirstFrame }
    private var recoveringInitialDrawable = false
    private var backgroundScrollAllowed = false
    private var scrollDeadline = 0.0
    private var scrollIdleTimer: Timer?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    init(owner: RealityWindowScene, preparesDashboard: Bool = false) {
        initialDashboard = preparesDashboard ? InitialDashboardPresentation() : nil
        self.owner = owner
        super.init(frame: .zero)
        renderer.environment.background = .color(NSColor(DashboardTheme.background))
        frozenImage.imageScaling = .scaleAxesIndependently
        addSubview(frozenImage)
        addSubview(renderer)
        owner.attach(self)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    override func layout() {
        super.layout(); renderer.frame = bounds; frozenImage.frame = bounds; synchronize()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { initialDashboard?.detach(); suspend(); return }
        initialDashboard?.attach(to: window) { [weak self] image in self?.presentFirstFrame(image) }
        // Only this window's visibility coordinator may freeze the shared scene.
        // Dashboard subtree observers also publish lifecycle notifications.
        resume()
    }
    func synchronize() {
        owner.resize(bounds.size)
        owner.synchronizeAnchors()
        prepareFirstFrame()
    }

    func prepareFirstFrame() {
        guard let initialDashboard, window != nil, !bounds.isEmpty, let gauge = owner.initialDashboardGauge else { return }
        initialDashboard.render(gauge: gauge, stageSize: renderer.bounds.size) { [weak self] completion in
            guard let self else { return }
            self.renderer.snapshot(saveToHDR: false, completion: completion)
        }
    }
    private func presentFirstFrame(_ image: NSImage?) {
        initialDashboard = nil
        guard let image else {
            recoveringInitialDrawable = true
            // Visibility can change while the initial drawable is unavailable.
            // Reconcile native geometry again after WindowServer reveals us.
            owner.requestLayoutSync()
            return
        }
        frozenImage.image = image
        if freezeAfterFirstFrame {
            suspended = true
            renderer.removeFromSuperview()
        }
    }
    func allowBackgroundScroll(_ allowed: Bool) {
        backgroundScrollAllowed = allowed
        if !allowed { scrollIdleTimer?.invalidate(); scrollIdleTimer = nil }
    }

    // macOS scrolls a visible window under the pointer without activating it.
    // Allow that native gesture to update the 3D surfaces, then freeze again.
    func nativeScrollDidChange() {
        guard backgroundScrollAllowed, window != nil else { return }
        scrollDeadline = ProcessInfo.processInfo.systemUptime + 0.18
        if suspended { resume() }
        guard scrollIdleTimer == nil else { return }
        let timer = Timer(timeInterval: 0.18, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                guard ProcessInfo.processInfo.systemUptime >= self.scrollDeadline else { return }
                self.scrollIdleTimer?.invalidate(); self.scrollIdleTimer = nil
                if self.backgroundScrollAllowed { self.suspend() }
            }
        }
        scrollIdleTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    func suspend() {
        if initialDashboard != nil { freezeAfterFirstFrame = true; return }
        guard !suspended else { return }
        suspended = true
        suspensionGeneration += 1
        let generation = suspensionGeneration
        owner.root.stopAllAnimations(recursive: true)
        owner.cancelNavigationAnimations()
        // Keep a static image when the window is visible but inactive. A stale
        // asynchronous snapshot must never remove a renderer that has resumed.
        renderer.snapshot(saveToHDR: false) { [weak self] image in
            guard let self, self.suspended, self.suspensionGeneration == generation else { return }
            if self.recoveringInitialDrawable, self.owner.nativePage?.page == .home || self.owner.nativePage?.page == nil {
                guard let image, let gauge = self.owner.initialDashboardGauge,
                      InitialDashboardPresentation.containsGauge(image, frame: gauge, stageSize: self.bounds.size) else {
                    // A timeout restores interaction. Keep Metal live until it
                    // has real artwork, including if the window is inactive.
                    self.suspended = false
                    return
                }
            }
            if let image {
                self.recoveringInitialDrawable = false
                self.frozenImage.image = image
            }
            self.renderer.removeFromSuperview()
        }
    }
    func resume() {
        let needsWake = suspended || freezeAfterFirstFrame || renderer.superview == nil
        freezeAfterFirstFrame = false
        suspensionGeneration += 1
        suspended = false
        if renderer.superview == nil { addSubview(renderer); renderer.frame = bounds }
        if needsWake {
            synchronize()
            owner.resumePausedRings()
        }
    }
    func stop() {
        initialDashboard?.detach(); initialDashboard = nil
        allowBackgroundScroll(false)
        freezeAfterFirstFrame = false
        suspended = true
        suspensionGeneration += 1
        owner.root.stopAllAnimations(recursive: true)
        owner.cancelNavigationAnimations()
        owner.detach(self)
        renderer.removeFromSuperview(); frozenImage.image = nil
    }
    isolated deinit {
        scrollIdleTimer?.invalidate()
        scrollIdleTimer = nil
    }
}
