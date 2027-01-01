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

struct SurfaceTransform: Equatable {
    var angle: Double = 0
    var tilt: Double = 0
    var faceScale: CGFloat = 1
}

struct SurfaceAttachment: Equatable {
    var viewportID: UUID? = nil
    var parentID: UUID? = nil
    var layoutFrame: CGRect? = nil
    var facePoint: CGPoint? = nil
    var rowOffset: CGFloat? = nil
    var rowSpacing: CGFloat = 4
    var rowVerticalShift: CGFloat = 0
    var insidePage = false
}

struct SurfaceControlState: Equatable {
    var flipToken = 0
    var allowsFlip = true
    var switchOn: Bool? = nil
    var progress: Double? = nil
    var progressIndeterminate = false
    var progressColor: NSColor? = nil
    var progressAnimated = true
}

struct SurfaceRingBehavior: Equatable {
    var animates = false
    var pauses = false
    var active = true
}

struct RealitySurfaceStyle: Equatable {
    var shape: RealityShape = .panel(10)
    var color = NSColor(DashboardTheme.panel)
    var depth: Float = 6
    var level: Float = 10
    var highlighted = false
    var selected = false
    var enabled = true
    var visible = true
    var transform = SurfaceTransform()
    var attachment = SurfaceAttachment()
    var control = SurfaceControlState()
    var ring = SurfaceRingBehavior()

    var angle: Double { get { transform.angle } set { transform.angle = newValue } }
    var tilt: Double { get { transform.tilt } set { transform.tilt = newValue } }
    var faceScale: CGFloat { get { transform.faceScale } set { transform.faceScale = newValue } }
    var viewportID: UUID? { get { attachment.viewportID } set { attachment.viewportID = newValue } }
    var parentID: UUID? { get { attachment.parentID } set { attachment.parentID = newValue } }
    var layoutFrame: CGRect? { get { attachment.layoutFrame } set { attachment.layoutFrame = newValue } }
    var facePoint: CGPoint? { get { attachment.facePoint } set { attachment.facePoint = newValue } }
    var rowOffset: CGFloat? { get { attachment.rowOffset } set { attachment.rowOffset = newValue } }
    var rowSpacing: CGFloat { get { attachment.rowSpacing } set { attachment.rowSpacing = newValue } }
    var rowVerticalShift: CGFloat { get { attachment.rowVerticalShift } set { attachment.rowVerticalShift = newValue } }
    var insidePage: Bool { get { attachment.insidePage } set { attachment.insidePage = newValue } }
    var flipToken: Int { get { control.flipToken } set { control.flipToken = newValue } }
    var allowsFlip: Bool { get { control.allowsFlip } set { control.allowsFlip = newValue } }
    var switchOn: Bool? { get { control.switchOn } set { control.switchOn = newValue } }
    var progress: Double? { get { control.progress } set { control.progress = newValue } }
    var progressIndeterminate: Bool { get { control.progressIndeterminate } set { control.progressIndeterminate = newValue } }
    var progressColor: NSColor? { get { control.progressColor } set { control.progressColor = newValue } }
    var progressAnimated: Bool { get { control.progressAnimated } set { control.progressAnimated = newValue } }
    var animatesRing: Bool { get { ring.animates } set { ring.animates = newValue } }
    var pausesRing: Bool { get { ring.pauses } set { ring.pauses = newValue } }
    var ringActive: Bool { get { ring.active } set { ring.active = newValue } }

    init(shape: RealityShape = .panel(10),
         color: NSColor = NSColor(DashboardTheme.panel),
         depth: Float = 6,
         level: Float = 10,
         highlighted: Bool = false,
         selected: Bool = false,
         enabled: Bool = true,
         angle: Double = 0,
         tilt: Double = 0,
         faceScale: CGFloat = 1,
         viewportID: UUID? = nil,
         parentID: UUID? = nil,
         layoutFrame: CGRect? = nil,
         facePoint: CGPoint? = nil,
         rowOffset: CGFloat? = nil,
         rowSpacing: CGFloat = 4,
         rowVerticalShift: CGFloat = 0,
         insidePage: Bool = false,
         visible: Bool = true,
         flipToken: Int = 0,
         allowsFlip: Bool = true,
         switchOn: Bool? = nil,
         progress: Double? = nil,
         progressIndeterminate: Bool = false,
         progressColor: NSColor? = nil,
         progressAnimated: Bool = true,
         animatesRing: Bool = false,
         pausesRing: Bool = false,
         ringActive: Bool = true) {
        self.shape = shape
        self.color = color
        self.depth = depth
        self.level = level
        self.highlighted = highlighted
        self.selected = selected
        self.enabled = enabled
        self.visible = visible
        self.transform = SurfaceTransform(angle: angle, tilt: tilt, faceScale: faceScale)
        self.attachment = SurfaceAttachment(viewportID: viewportID, parentID: parentID, layoutFrame: layoutFrame,
                                            facePoint: facePoint, rowOffset: rowOffset, rowSpacing: rowSpacing,
                                            rowVerticalShift: rowVerticalShift, insidePage: insidePage)
        self.control = SurfaceControlState(flipToken: flipToken, allowsFlip: allowsFlip, switchOn: switchOn,
                                           progress: progress, progressIndeterminate: progressIndeterminate,
                                           progressColor: progressColor, progressAnimated: progressAnimated)
        self.ring = SurfaceRingBehavior(animates: animatesRing, pauses: pausesRing, active: ringActive)
    }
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
                    if state.permitsRendering && visibility.phase.rendersMotion,
                       scene.stage?.suspended == true || scene.stage?.awaitingFirstFrameFreeze == true {
                        scene.stage?.resume()
                    }
                }
            }
            .onAppear {
                visibility.stagePhaseChanged = { [scene] phase in
                    if phase.rendersMotion {
                        scene.stage?.resume()
                        if let window = scene.stage?.window {
                            NotificationCenter.default.post(name: .dashboardDidThaw, object: window)
                        }
                    }
                }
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
