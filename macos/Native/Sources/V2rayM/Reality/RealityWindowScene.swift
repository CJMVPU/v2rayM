import Combine
import AppKit
import SwiftUI
import RealityKit

@MainActor final class RealityWindowScene {
    struct GlyphKey: Hashable {
        let character: Character
        let size: CGFloat
        let scale: CGFloat
        let tint: NSColor
    }
    private struct MeshKey: Hashable {
        let shape: RealityShape
        let size: CGSize
        let depth: Float
    }
    private struct MaterialKey: Hashable {
        let color: NSColor
        let highlighted: Bool
        let enabled: Bool
        let metallic: Bool
    }
    private let surfaceMaterials = WindowResourceCache<MaterialKey, SimpleMaterial>(limit: 128)
    private let flatMaterials = WindowResourceCache<NSColor, UnlitMaterial>(limit: 64)
    private let faceMaterials = WindowResourceCache<ObjectIdentifier, (CGImage, UnlitMaterial)>(limit: 32)
    private static let shadowMaterial: UnlitMaterial = {
        var shadow = UnlitMaterial(color: .black)
        shadow.blending = .transparent(opacity: .init(floatLiteral: 0.24))
        return shadow
    }()
    let numericGlyphs = WindowResourceCache<GlyphKey, RealityNumberFace.Glyph>(limit: 160)
    private let staticMeshes = WindowResourceCache<MeshKey, MeshResource>(limit: 128)
    var materialCacheCount: Int { surfaceMaterials.values.count }

    func mesh(for style: RealitySurfaceStyle, size: CGSize, cache: Bool = true) throws -> MeshResource {
        // Each animated arc owns its visible index range. Transient scroll-clipped sizes
        // bypass the shared LRU cache so they never evict steady-state UI meshes.
        if case .ring = style.shape {
            return try RealityGeometry.mesh(shape: style.shape, size: size, depth: style.depth)
        }
        let build: () throws -> MeshResource = {
            if style.shape == .dashboard(.card) {
                return try DashboardBodyAsset.card.mesh(cardSize: size)
            }
            return try RealityGeometry.mesh(shape: style.shape, size: size, depth: style.depth)
        }
        guard cache else { return try build() }
        let key = MeshKey(shape: style.shape, size: size, depth: style.depth)
        return try staticMeshes.value(for: key, make: build)
    }

    final class WeakAnchor {
        weak var view: RealitySurfaceAnchor?
        init(_ view: RealitySurfaceAnchor) { self.view = view }
    }
    private final class WeakViewport {
        weak var view: RealityViewportAnchor?
        init(_ view: RealityViewportAnchor) { self.view = view }
    }
    private var viewports: [UUID: WeakViewport] = [:]
    func registerViewport(_ view: RealityViewportAnchor) { viewports[view.id] = WeakViewport(view) }
    func removeViewport(_ id: UUID) { viewports.removeValue(forKey: id) }
    // One callback per native clip, independent of the number of controls in
    // a settings card. Nested clips keep their own membership.
    @MainActor final class ScrollObservation {
        let anchors = NSHashTable<RealitySurfaceAnchor>.weakObjects()
        var token: NSObjectProtocol?
        isolated deinit { if let token { NotificationCenter.default.removeObserver(token) } }
    }
    var scrolling: [ObjectIdentifier: ScrollObservation] = [:]

    struct Item {
        var frame: CGRect
        var localClip: CGRect?
        var style: RealitySurfaceStyle
        let entity: ModelEntity
    }
    weak var stage: RealityStageView?
    let root = AnchorEntity(world: .zero)
    let camera = Entity()
    weak var nativePage: PageFaceView?
    var anchors: [UUID: WeakAnchor] = [:]
    struct RowTurnMotion {
        let from: Float
        let to: Float
        let duration: Double
        var elapsed: Double = 0
        var angle: Float {
            let t = Float(min(1, max(0, duration > 0 ? elapsed / duration : 1)))
            let eased = t * t * (3 - 2 * t)
            return from + (to - from) * eased
        }
    }
    var items: [UUID: Item] = [:]
    var rowTurns: [UUID: RowTurnMotion] = [:]
    private var childIDs: [UUID: Set<UUID>] = [:]
    private var faces: [UUID: (CGImage, ModelEntity, CGSize)] = [:]
    var turnTimes: [UUID: Double] = [:]
    struct Slide {
        var from: Float
        var to: Float
        var elapsed: Double = 0
    }
    var slides: [UUID: Slide] = [:]
    struct ControlHover {
        let markID: UUID
        let highlightColor: NSColor
        var from: Float
        var to: Float
        var elapsed: Double = 0
        var duration: Double
        var enabled: Bool
        var progress: Float {
            let t = Float(min(1, max(0, elapsed / max(0.001, duration))))
            return from + (to - from) * t * t * (3 - 2 * t)
        }
    }
    var controlHovers: [UUID: ControlHover] = [:]
    var controlHoverLevels: [UUID: Float] = [:]
    var controlHoverMarkVisible: [UUID: Bool] = [:]
    final class WeakNumberFace {
        weak var value: RealityNumberFace?
        init(_ value: RealityNumberFace) { self.value = value }
    }
    var numberFaces: [ObjectIdentifier: WeakNumberFace] = [:]
    struct RingMotion {
        let mesh: MeshResource
        let from: Double
        let to: Double
        var elapsed = 0.0
        var fromResume = false
        var fraction: Double {
            let t = min(1, elapsed / 1.2)
            return from + (to - from) * t * t * (3 - 2 * t)
        }
    }
    var rings: [UUID: RingMotion] = [:]
    var ringDisplayedFractions: [UUID: Double] = [:]
    var ringResumedIDs: Set<UUID> = []
    struct ProgressMotion {
        var width: CGFloat
        var height: CGFloat
        var displayed: Double
        var target: Double
        var indeterminate: Bool
        var phase: Double
        var color: NSColor
    }
    var progressTracks: [UUID: ProgressMotion] = [:]
    var progressDisplayed: [UUID: Double] = [:]
    var motionSubscription: (any Cancellable)?
    var size = CGSize.zero
    var layoutSyncQueued = false
    var needsScrollAncestorCheck = false
    private(set) var meshBuilds = 0
    var entityCount: Int { items.count }
    var initialDashboardGauge: CGRect? {
        let page = items.values.filter { $0.style.insidePage && $0.entity.isActive && $0.entity.parent === root }
        guard page.contains(where: { $0.style.shape == .dashboard(.dial) }),
              page.contains(where: { $0.style.shape == .dashboard(.card) }) else { return nil }
        return page.filter { $0.style.shape == .ringTrack }.map(\.frame).max { $0.width < $1.width }
    }
    var activeNavigationFlips: Int { turnTimes.count }
    init() {
        camera.position = [0, 0, 4]
        root.addChild(camera)
        let key = DirectionalLight()
        key.light.intensity = 1600
        key.look(at: .zero, from: [-1, 2, 4], relativeTo: nil)
        root.addChild(key)
        let fill = DirectionalLight()
        fill.light.intensity = 500
        fill.look(at: .zero, from: [2, -1, 3], relativeTo: nil)
        root.addChild(fill)
    }
    func attach(_ stage: RealityStageView) {
        self.stage = stage
        stage.renderer.scene.addAnchor(root)
    }
    func detach(_ stage: RealityStageView) {
        guard self.stage === stage else { return }
        stage.renderer.scene.removeAnchor(root); self.stage = nil
    }
    func register(_ view: RealitySurfaceAnchor) { anchors[view.surfaceID] = WeakAnchor(view) }
    func isRegistered(_ view: RealitySurfaceAnchor) -> Bool { anchors[view.surfaceID]?.view === view }
    func remove(_ id: UUID) {
        rowTurns.removeValue(forKey: id)
        turnTimes.removeValue(forKey: id)
        rings.removeValue(forKey: id)
        ringDisplayedFractions.removeValue(forKey: id)
        ringResumedIDs.remove(id)
        progressTracks.removeValue(forKey: id)
        progressDisplayed.removeValue(forKey: id)
        slides.removeValue(forKey: id)
        if let hover = controlHovers.removeValue(forKey: id) {
            controlHoverMarkVisible.removeValue(forKey: hover.markID)
        }
        controlHoverLevels.removeValue(forKey: id)
        controlHoverMarkVisible.removeValue(forKey: id)
        retireClockIfIdle()
        if let parent = items[id]?.style.parentID { unlink(id, from: parent) }
        childIDs.removeValue(forKey: id)
        items.removeValue(forKey: id)?.entity.removeFromParent(); anchors.removeValue(forKey: id); faces.removeValue(forKey: id)
    }
    private func unlink(_ child: UUID, from parent: UUID) {
        childIDs[parent]?.remove(child)
        if childIDs[parent]?.isEmpty == true { childIDs.removeValue(forKey: parent) }
    }

    private struct ResolvedGeometry {
        let frame: CGRect
        let clipped: CGRect
        let localClip: CGRect?
    }

    private func resolveClippedFrame(id: UUID, frame: CGRect, visible: CGRect, style: RealitySurfaceStyle) -> ResolvedGeometry? {
        var frame = frame
        // AppKit conversions introduce sub-ULP extent changes during translation.
        // Preserve true subpixel positions and compare sizes at the renderer's precision.
        frame.size = CGSize(width: CGFloat(Float(frame.width)), height: CGFloat(Float(frame.height)))
        var visible = visible
        if let viewportID = style.viewportID {
            guard let viewport = viewports[viewportID]?.view, let stage, viewport.window === stage.window else {
                items[id]?.entity.isEnabled = false
                return nil
            }
            visible = visible.intersection(viewport.convert(viewport.bounds, to: stage))
        }
        guard frame.width.isFinite, frame.height.isFinite, frame.width > 0, frame.height > 0,
              !visible.isNull, visible.width > 0, visible.height > 0 else {
            items[id]?.entity.isEnabled = false
            return nil
        }
        let intersection = frame.intersection(visible)
        guard !intersection.isEmpty else {
            items[id]?.entity.isEnabled = false
            return nil
        }
        let useLocalClip = RealityViewportClip.supported && style.viewportID != nil && style.parentID == nil
        var clipped = useLocalClip || style.angle != 0 || style.tilt != 0 ? frame : intersection
        clipped.size = CGSize(width: CGFloat(Float(clipped.width)), height: CGFloat(Float(clipped.height)))
        let localClip = useLocalClip && intersection != frame
            ? intersection.offsetBy(dx: -frame.minX, dy: -frame.minY) : nil
        return ResolvedGeometry(frame: frame, clipped: clipped, localClip: localClip)
    }

    private func applyGeometry(to entity: ModelEntity, size: CGSize, style: RealitySurfaceStyle, cacheMesh: Bool = true) -> Bool {
        if style.shape == .group {
            entity.model = nil
        } else if case .glyph(let asset) = style.shape {
            do {
                let glyph = try asset.instance(size: size, depth: style.depth, material: material(style), fit: true)
                entity.children.removeAll()
                entity.addChild(glyph)
            } catch {
                NSLog("Control asset %@: %@", asset.rawValue, String(describing: error))
                return false
            }
        } else if style.switchOn != nil {
            guard let track = try? ControlAsset.switchTrack.instance(size: size, depth: style.depth, material: material(style)) else { return false }
            entity.findEntity(named: ControlAsset.switchTrack.rawValue)?.removeFromParent()
            entity.addChild(track)
        } else if case .symbol(let symbol) = style.shape {
            entity.model = nil
            entity.children.removeAll()
            do {
                let asset = try RealityNavigationAssets.load(symbol, selected: style.selected)
                asset.scale = SIMD3<Float>(repeating: Float(min(size.width, size.height)) / 2000)
                // Center the model itself. Book pages and recessed details
                // need not have their authored origin at the visual midpoint.
                asset.position -= asset.visualBounds(relativeTo: nil).center
                entity.addChild(asset)
            } catch {
                // This is a packaging fault, not a silent flat-icon fallback.
                NSLog("v2rayM navigation asset %@ could not load: %@", symbol.rawValue, String(describing: error))
                entity.isEnabled = false
                return false
            }
        } else if case .dashboard(let body) = style.shape {
            do {
                let shell: Entity
                if body == .card {
                    guard let materials = DashboardBodyAsset.cardMaterials else { throw CocoaError(.fileReadCorruptFile) }
                    shell = ModelEntity(mesh: try mesh(for: style, size: size, cache: cacheMesh), materials: materials)
                } else {
                    shell = try body.load()
                }
                shell.name = "dashboard-shell"
                shell.scale = [Float(size.width) / 1000, Float(size.height) / 1000, style.depth / 1000]
                entity.findEntity(named: "dashboard-shell")?.removeFromParent()
                entity.addChild(shell)
            } catch {
                NSLog("Dashboard asset %@: %@", body.rawValue, String(describing: error))
                entity.isEnabled = false
                return false
            }
        } else {
            guard let mesh = try? self.mesh(for: style, size: size, cache: cacheMesh) else {
                entity.isEnabled = false
                return false
            }
            if style.rowOffset != nil {
                let pivot = (entity.findEntity(named: "row-pivot") as? ModelEntity) ?? ModelEntity()
                pivot.name = "row-pivot"
                pivot.model = ModelComponent(mesh: mesh, materials: [material(style)])
                if pivot.parent == nil { entity.addChild(pivot) }
            } else if case .cardPanel = style.shape, let satin = DashboardBodyAsset.cardFace {
                entity.model = ModelComponent(mesh: mesh, materials: [material(style), cardFaceMaterial(for: style, fallback: satin)])
            } else if case .well = style.shape {
                entity.model = ModelComponent(mesh: mesh, materials: wellMaterials(for: style))
            } else if case .shadow = style.shape {
                entity.model = ModelComponent(mesh: mesh, materials: [Self.shadowMaterial])
            } else if case .ring = style.shape {
                entity.model = ModelComponent(mesh: mesh, materials: [RingVisualResources.ringMaterial(for: style.color)])
            } else if style.shape == .ringTrack {
                entity.model = ModelComponent(mesh: mesh, materials: [material(style)])
                RealityRingMesh.attachTrackAnchor(to: entity, size: size)
            } else if style.level < 0 || style.shape == .panel(0) {
                entity.model = ModelComponent(mesh: mesh, materials: [flatMaterial(style.color)])
            } else {
                entity.model = ModelComponent(mesh: mesh, materials: [material(style)])
            }
        }
        meshBuilds += 1
        return true
    }

    private func applySurfaceColor(to entity: ModelEntity, style: RealitySurfaceStyle) {
        if case .glyph(let asset) = style.shape {
            (entity.findEntity(named: asset.rawValue) as? ModelEntity)?.model?.materials = [material(style)]
        } else if case .cardPanel = style.shape, let satin = DashboardBodyAsset.cardFace {
            entity.model?.materials = [material(style), cardFaceMaterial(for: style, fallback: satin)]
        } else if case .well = style.shape {
            entity.model?.materials = wellMaterials(for: style)
        } else if case .ring = style.shape {
            entity.model?.materials = [RingVisualResources.ringMaterial(for: style.color)]
        } else {
            entity.model?.materials = [material(style)]
        }
    }

    private func updateRingMotion(id: UUID, entity: ModelEntity, mesh: MeshResource, size: CGSize, fraction: Double,
                                  previous: Item?, geometryChanged: Bool, style: RealitySurfaceStyle) {
        let suspended = stage?.suspended == true || style.pausesRing
        if suspended {
            // Stop ring motion in place without snapping to the background target.
            let held: Double
            if let active = rings.removeValue(forKey: id) {
                held = active.fraction
            } else if let shown = ringDisplayedFractions[id] {
                held = shown
            } else if case .ring(let oldFraction) = previous?.style.shape {
                held = oldFraction
            } else {
                held = fraction
            }
            ringDisplayedFractions[id] = held
            ringResumedIDs.insert(id)
            RealityRingMesh.reveal(held, on: mesh)
            RealityRingMesh.updateDecorations(on: entity, size: size, fraction: held, color: style.color, active: style.ringActive, moving: false)
            retireClockIfIdle()
        } else if !style.animatesRing || stage == nil {
            rings.removeValue(forKey: id)
            ringResumedIDs.remove(id)
            ringDisplayedFractions[id] = fraction
            RealityRingMesh.reveal(fraction, on: mesh)
            RealityRingMesh.updateDecorations(on: entity, size: size, fraction: fraction, color: style.color, active: style.ringActive, moving: false)
            retireClockIfIdle()
        } else if previous == nil {
            ringResumedIDs.remove(id)
            if fraction > 0 {
                // A dashboard can become visible with traffic already sampled.
                // Animate that first nonzero reading from an empty ring too.
                rings[id] = RingMotion(mesh: mesh, from: 0, to: fraction)
                ringDisplayedFractions[id] = 0
                RealityRingMesh.reveal(0, on: mesh)
                RealityRingMesh.updateDecorations(on: entity, size: size, fraction: 0, color: style.color, active: style.ringActive, moving: true)
                startMotionClock()
            } else {
                rings.removeValue(forKey: id)
                ringDisplayedFractions[id] = 0
                RealityRingMesh.reveal(0, on: mesh)
                RealityRingMesh.updateDecorations(on: entity, size: size, fraction: 0, color: style.color, active: style.ringActive, moving: false)
                retireClockIfIdle()
            }
        } else if geometryChanged {
            let fromResume = ringResumedIDs.remove(id) != nil
            let current = rings[id]?.fraction ?? ringDisplayedFractions[id] ?? fraction
            if abs(current - fraction) > 1e-6 {
                rings[id] = RingMotion(mesh: mesh, from: current, to: fraction, fromResume: fromResume)
                ringDisplayedFractions[id] = current
                RealityRingMesh.reveal(current, on: mesh)
                RealityRingMesh.updateDecorations(on: entity, size: size, fraction: current, color: style.color, active: style.ringActive, moving: true)
                startMotionClock()
            } else {
                rings.removeValue(forKey: id)
                ringDisplayedFractions[id] = fraction
                RealityRingMesh.reveal(fraction, on: mesh)
                RealityRingMesh.updateDecorations(on: entity, size: size, fraction: fraction, color: style.color, active: style.ringActive, moving: false)
                retireClockIfIdle()
            }
        } else {
            let fromResume = ringResumedIDs.remove(id) != nil
            let previousFraction: Double
            if case .ring(let oldFraction) = previous?.style.shape { previousFraction = oldFraction }
            else { previousFraction = fraction }
            let current = rings[id]?.fraction ?? ringDisplayedFractions[id] ?? previousFraction
            if abs(current - fraction) > 1e-6 {
                rings[id] = RingMotion(mesh: mesh, from: current, to: fraction, fromResume: fromResume)
                ringDisplayedFractions[id] = current
                RealityRingMesh.updateDecorations(on: entity, size: size, fraction: current, color: style.color, active: style.ringActive, moving: true)
                startMotionClock()
            } else if rings[id] != nil {
                rings.removeValue(forKey: id)
                ringDisplayedFractions[id] = fraction
                RealityRingMesh.reveal(fraction, on: mesh)
                RealityRingMesh.updateDecorations(on: entity, size: size, fraction: fraction, color: style.color, active: style.ringActive, moving: false)
                retireClockIfIdle()
            } else {
                ringDisplayedFractions[id] = fraction
                RealityRingMesh.updateDecorations(on: entity, size: size, fraction: fraction, color: style.color, active: style.ringActive, moving: false)
            }
        }
    }

    private func updateTitleBarFace(on entity: ModelEntity, style: RealitySurfaceStyle) {
        guard let shell = entity.findEntity(named: "dashboard-shell") else { return }
        let tone = style.selected ? DashboardTheme.selectedPanel : style.highlighted ? DashboardTheme.line : DashboardTheme.raised
        let face = flatMaterial(NSColor(tone))
        func applyFace(_ part: Entity) {
            if let model = part as? ModelEntity, var component = model.model, component.materials.count >= 5 {
                component.materials[4] = face
                model.model = component
            }
            for child in part.children { applyFace(child) }
        }
        applyFace(shell)
    }

    private func syncParentLink(id: UUID, previousParent: UUID?, newParent: UUID?) {
        guard previousParent != newParent else { return }
        if let parent = previousParent { unlink(id, from: parent) }
        if let parent = newParent { childIDs[parent, default: []].insert(id) }
    }

    func update(_ id: UUID, frame: CGRect, visible: CGRect, style: RealitySurfaceStyle) {
        guard let resolved = resolveClippedFrame(id: id, frame: frame, visible: visible, style: style) else { return }
        let previous = items[id]
        let entity = previous?.entity ?? ModelEntity()
        if resolved.localClip != previous?.localClip {
            if let localClip = resolved.localClip {
                RealityViewportClip.apply(localClip, in: CGRect(origin: .zero, size: resolved.frame.size), to: entity)
            } else { RealityViewportClip.clear(entity) }
        }
        if var existing = previous, existing.frame.size == resolved.clipped.size, existing.style == style {
            let moved = existing.frame.origin != resolved.clipped.origin
            existing.frame = resolved.clipped
            existing.localClip = resolved.localClip
            if moved || previous?.localClip != resolved.localClip { items[id] = existing }
            entity.isEnabled = controlHoverMarkVisible[id] ?? style.visible
            if moved || style.parentID != nil { place(id) }
            if moved { placeChildren(of: id) }
            return
        }
        if previous == nil { entity.name = "surface-" + id.uuidString }
        let geometryChanged = previous?.frame.size != resolved.clipped.size
            || !style.shape.sharesGeometry(with: previous?.style.shape)
            || previous?.style.depth != style.depth
        let selectionChanged = previous?.style.selected != style.selected
        let cardPanelSelectionChanged: Bool = {
            if selectionChanged, case .cardPanel = style.shape { return true }
            return false
        }()
        if geometryChanged || (selectionChanged && style.shape.isNavigationSymbol) {
            let cacheMesh = resolved.clipped.size == resolved.frame.size
            guard applyGeometry(to: entity, size: resolved.clipped.size, style: style, cacheMesh: cacheMesh) else { return }
        } else if previous?.style.color != style.color || previous?.style.highlighted != style.highlighted || previous?.style.enabled != style.enabled || cardPanelSelectionChanged {
            applySurfaceColor(to: entity, style: style)
        }
        if case .ring(let fraction) = style.shape, let mesh = entity.model?.mesh {
            updateRingMotion(id: id, entity: entity, mesh: mesh, size: resolved.clipped.size, fraction: fraction, previous: previous, geometryChanged: geometryChanged, style: style)
        }
        if style.shape == .dashboard(.titleBar),
           geometryChanged || selectionChanged || previous?.style.highlighted != style.highlighted {
            updateTitleBarFace(on: entity, style: style)
        }
        if style.faceScale != (previous?.style.faceScale ?? 1) {
            entity.scale = SIMD3(repeating: Float(style.faceScale))
        }
        entity.isEnabled = controlHoverMarkVisible[id] ?? style.visible
        if case .symbol = style.shape, !style.allowsFlip || !style.enabled {
            turnTimes.removeValue(forKey: id)
            retireClockIfIdle()
        }
        if turnTimes[id] == nil && style.rowOffset == nil { entity.orientation = Self.orientation(style) }
        syncParentLink(id: id, previousParent: previous?.style.parentID, newParent: style.parentID)
        items[id] = Item(frame: resolved.clipped, localClip: resolved.localClip, style: style, entity: entity)
        place(id)
        if style.progress != nil {
            updateProgressTrack(id, width: resolved.clipped.width, height: resolved.clipped.height, style: style)
        } else if previous?.style.progress != nil {
            progressTracks.removeValue(forKey: id)
            progressDisplayed.removeValue(forKey: id)
            retireClockIfIdle()
        }
        if let on = style.switchOn {
            updateSwitch(id, on: on, previous: previous?.style.switchOn, animated: style.allowsFlip)
        }
        placeChildren(of: id)
        if case .symbol = style.shape {
            tintNavigation(entity, style: style)
            if previous != nil, previous?.style.flipToken != style.flipToken, style.allowsFlip, style.enabled {
                flipNavigation(id)
            }
        }
    }
    static func orientation(_ style: RealitySurfaceStyle) -> simd_quatf {
        simd_quatf(angle: Float(style.angle * .pi / 180), axis: [0,1,0]) * simd_quatf(angle: Float(style.tilt * .pi / 180), axis: [1,0,0])
    }
    private func tintNavigation(_ entity: Entity, style: RealitySurfaceStyle) {
        entity.components.set(OpacityComponent(opacity: style.enabled ? 1 : 0.4))
        // Preserve the authored colours, including the book's textured cover.
        let size: Float = style.highlighted && style.enabled ? 1.07 : 1
        entity.scale = SIMD3(repeating: size)
    }

    private func placeChildren(of parent: UUID) {
        guard let children = childIDs[parent] else { return }
        for child in children { place(child) }
    }

    func place(_ id: UUID) {
        guard let item = items[id] else { return }
        let world = Self.position(item.frame, viewport: size, level: item.style.level)
        if let parentID = item.style.parentID, parentID != id, let parent = items[parentID] {
            if let point = item.style.facePoint {
                item.entity.position = [Float(point.x - parent.frame.width/2)/1000, Float(parent.frame.height/2 - point.y)/1000,
                    (parent.style.depth + item.style.depth)/2000 + 0.00025]
                item.entity.isEnabled = item.style.visible && cos(parent.style.angle * .pi/180) >= 0
            } else if item.style.rowOffset != nil {
                item.entity.position = [0, -Float(item.frame.midY)/1000, (parent.style.depth + Float(item.frame.height) + item.style.depth)/2000 + 0.0002]
                item.entity.isEnabled = item.style.visible && cos(parent.style.angle * .pi/180) >= 0
            } else {
                item.entity.position = world - Self.position(parent.frame, viewport: size, level: parent.style.level)
            }
            if item.entity.parent !== parent.entity { parent.entity.addChild(item.entity) }
        } else if item.style.parentID != nil {
            item.entity.removeFromParent()
        } else {
            item.entity.position = world
            if item.entity.parent !== root { root.addChild(item.entity) }
        }
    }
    private func wellMaterials(for style: RealitySurfaceStyle) -> [UnlitMaterial] {
        if style.progress != nil {
            return [
                flatMaterial(NSColor(srgbRed: 0.22, green: 0.24, blue: 0.27, alpha: 1)),
                flatMaterial(style.color)
            ]
        }
        let rim: NSColor
        let floor: NSColor
        if !style.enabled {
            rim = NSColor(srgbRed: 0.16, green: 0.17, blue: 0.19, alpha: 1)
            floor = NSColor(srgbRed: 0.08, green: 0.084, blue: 0.092, alpha: 1)
        } else if style.highlighted {
            rim = NSColor(DashboardTheme.accent)
            floor = NSColor(srgbRed: 0.09, green: 0.10, blue: 0.115, alpha: 1)
        } else {
            rim = NSColor(srgbRed: 0.24, green: 0.25, blue: 0.28, alpha: 1)
            floor = NSColor(srgbRed: 0.075, green: 0.078, blue: 0.086, alpha: 1)
        }
        return [flatMaterial(rim), flatMaterial(floor)]
    }

    private func cardFaceMaterial(for style: RealitySurfaceStyle, fallback: any RealityKit.Material) -> any RealityKit.Material {
        if style.selected {
            return flatMaterial(InterfacePalette.primarySurface)
        }
        if style.highlighted && style.enabled {
            return flatMaterial(NSColor(srgbRed: 0.175, green: 0.18, blue: 0.19, alpha: 1))
        }
        return fallback
    }

    private func flatMaterial(_ color: NSColor) -> UnlitMaterial {
        flatMaterials.value(for: color) {
            var material = UnlitMaterial(applyPostProcessToneMap: false)
            material.color = .init(tint: color)
            return material
        }
    }

    static func makeMaterial(_ style: RealitySurfaceStyle) -> SimpleMaterial {
        let metallic = style.level < 0 || style.shape == .panel(0)
        let base = style.color.usingColorSpace(.deviceRGB) ?? style.color
        let color = style.highlighted && style.enabled ? base.blended(withFraction: 0.22, of: .white)! : base
        return SimpleMaterial(color: style.enabled ? color : color.blended(withFraction: 0.45, of: .darkGray)!,
                              roughness: style.highlighted ? 0.65 : 0.78, isMetallic: metallic)
    }

    func material(_ style: RealitySurfaceStyle) -> SimpleMaterial {
        let key = MaterialKey(color: style.color, highlighted: style.highlighted, enabled: style.enabled,
                              metallic: style.level < 0 || style.shape == .panel(0))
        return surfaceMaterials.value(for: key) { Self.makeMaterial(style) }
    }

    func clearFace(for id: UUID) {
        faces.removeValue(forKey: id)?.1.removeFromParent()
    }

    func setFace(_ image: CGImage, for id: UUID) {
        guard let item = items[id] else { return }
        let existing = faces[id]
        if existing?.0 === image, existing?.2 == item.frame.size { return }
        let key = ObjectIdentifier(image)
        let material: UnlitMaterial
        if let cached = faceMaterials.values[key], cached.0 === image {
            material = faceMaterials.value(for: key) { cached }.1
        } else {
            guard let texture = try? TextureResource(image: image, options: .init(semantic: .color)) else { return }
            var built = UnlitMaterial()
            built.color = .init(tint: .white, texture: .init(texture))
            built.blending = .transparent(opacity: .init(floatLiteral: 1))
            faceMaterials.values.removeValue(forKey: key)
            material = faceMaterials.value(for: key) { (image, built) }.1
        }
        let face = existing?.1 ?? ModelEntity()
        if existing?.2 == item.frame.size, let mesh = face.model?.mesh {
            face.model = ModelComponent(mesh: mesh, materials: [material])
        } else {
            face.model = ModelComponent(mesh: .generatePlane(width: Float(item.frame.width) / 1000,
                                                             height: Float(item.frame.height) / 1000), materials: [material])
        }
        face.position.z = item.style.depth / 2000 + 0.0001
        if face.parent == nil { (item.entity.findEntity(named: "row-pivot") ?? item.entity).addChild(face) }
        faces[id] = (image, face, item.frame.size)
    }

    func attachDrawing(_ entity: Entity, to id: UUID) {
        guard let item = items[id] else { return }
        if entity.parent !== item.entity { item.entity.addChild(entity) }
        let depth = item.style.depth / 2000 + 0.0002
        if entity.position.z != depth { entity.position.z = depth }
    }
}
