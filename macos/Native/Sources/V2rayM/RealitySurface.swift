import Combine
import AppKit
import SwiftUI
import RealityKit

/// A single point-aligned RealityKit scene owns the window's visual surfaces.
/// Native views remain responsible for focus, editing, accessibility and actions.
/// Rendering never reads AppModel or performs network operations.
enum RealityShape: Hashable {
    case panel(CGFloat)
    case disc, group
    case well(CGFloat), cardPanel(CGFloat), shadow(CGFloat), glyph(ControlAsset)
    case ring(Double), ringTrack
    case dashboard(DashboardBodyAsset)
    case symbol(RealityNavigationSymbol)

    func sharesGeometry(with previous: RealityShape?) -> Bool {
        if case .ring = self, case .ring = previous { return true }
        return self == previous
    }

    var isNavigationSymbol: Bool {
        if case .symbol = self { return true }
        return false
    }
}

struct RealitySurfaceStyle: Equatable {
    var shape: RealityShape = .panel(10)
    var color = NSColor(DashboardTheme.panel)
    var depth: Float = 6
    var level: Float = 10
    var highlighted = false
    var selected = false
    var enabled = true
    var angle: Double = 0
    var tilt: Double = 0
    var faceScale: CGFloat = 1
    var viewportID: UUID? = nil
    var parentID: UUID? = nil
    var layoutFrame: CGRect?
    var facePoint: CGPoint?
    var rowOffset: CGFloat? = nil
    var insidePage = false
    var visible = true
    var flipToken = 0
    var allowsFlip = true
    var switchOn: Bool? = nil
    var progress: Double? = nil
    var progressOffset: Double = 0
    var animatesRing = false
    var pausesRing = false
}

private struct RealitySceneKey: EnvironmentKey {
    static let defaultValue: RealityWindowScene? = nil
}
private struct RealityParentKey: EnvironmentKey { static let defaultValue: UUID? = nil }
private struct RealityContentVisibleKey: EnvironmentKey { static let defaultValue = true }
extension EnvironmentValues {
    @Entry var isRealityPage = false
    @Entry var presentsInitialDashboard = false
    var realityParentSurface: UUID? {
        get { self[RealityParentKey.self] }
        set { self[RealityParentKey.self] = newValue }
    }
    var realityContentVisible: Bool {
        get { self[RealityContentVisibleKey.self] }
        set { self[RealityContentVisibleKey.self] = newValue }
    }
    var realityScene: RealityWindowScene? {
        get { self[RealitySceneKey.self] }
        set { self[RealitySceneKey.self] = newValue }
    }
}

struct RealityWindow<Content: View>: View {
    @Environment(\.dashboardVisibilityOverride) private var visibilityOverride
    @Environment(\.presentsInitialDashboard) private var presentsInitialDashboard
    @State private var scene = RealityWindowScene()
    @StateObject private var visibility = DashboardVisibilityCoordinator()
    @ViewBuilder var content: Content
    var body: some View {
        content
            .coordinateSpace(name: ObjectIdentifier(scene))
            .environment(\.realityScene, scene)
            .environment(\.windowVisibility, visibility)
            .environment(\.dashboardMotionEnabled, visibilityOverride ?? visibility.phase.rendersMotion)
            .background { RealityStage(scene: scene, preparesDashboard: presentsInitialDashboard).allowsHitTesting(false).accessibilityHidden(true) }
            .background {
                DashboardVisibilityObserver(rendering: visibilityOverride ?? visibility.phase.rendersMotion) { state in
                    if let visibilityOverride {
                        if visibilityOverride { scene.stage?.resume() } else { scene.stage?.suspend() }
                        return
                    }
                    scene.stage?.allowBackgroundScroll(!state.appActive && !state.requiresImmediatePause && !state.occluded)
                    if !state.permitsRendering { scene.stage?.suspend() }
                    visibility.update(state)
                    if state.permitsRendering && visibility.phase.rendersMotion { scene.stage?.resume() }
                }
            }
            .onAppear {
                visibility.stagePhaseChanged = { [scene] phase in
                    if phase.rendersMotion { scene.stage?.resume() }
                }
            }
            .onChange(of: visibility.phase) { _, phase in
                if phase.rendersMotion { scene.stage?.resume() }
            }
            .onDisappear { visibility.stagePhaseChanged = nil; visibility.stop() }
    }
}

extension View {
    func realitySurface(_ style: RealitySurfaceStyle = .init()) -> some View {
        background { RealitySurface(style: style).allowsHitTesting(false).accessibilityHidden(true) }
    }
}

struct RealitySurface: NSViewRepresentable {
    var style: RealitySurfaceStyle
    var id: UUID? = nil
    // Authored window-space geometry cannot be parented to a card face.
    var attachesToSceneRoot = false
    @Environment(\.realityScene) private var scene
    @Environment(\.realityParentSurface) private var parent
    @Environment(\.realityViewport) private var viewport
    @Environment(\.realityContentVisible) private var visible
    @Environment(\.isRealityPage) private var insidePage
    func makeNSView(context: Context) -> RealitySurfaceAnchor { RealitySurfaceAnchor(id: id ?? UUID()) }
    func updateNSView(_ view: RealitySurfaceAnchor, context: Context) {
        var style = style; style.insidePage = insidePage; style.parentID = attachesToSceneRoot ? nil : parent; style.visible = visible; style.viewportID = viewport
        view.configure(scene: scene, style: style)
    }
    static func dismantleNSView(_ view: RealitySurfaceAnchor, coordinator: ()) { view.detach() }
}
