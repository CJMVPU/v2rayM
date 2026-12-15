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
    let numericGlyphs = WindowResourceCache<GlyphKey, RealityNumberFace.Glyph>(limit: 160)
    private let staticMeshes = WindowResourceCache<MeshKey, MeshResource>(limit: 128)

    func mesh(for style: RealitySurfaceStyle, size: CGSize) throws -> MeshResource {
        // Each animated arc owns its visible index range.
        if case .ring = style.shape {
            return try RealityGeometry.mesh(shape: style.shape, size: size, depth: style.depth)
        }
        let key = MeshKey(shape: style.shape, size: size, depth: style.depth)
        return try staticMeshes.value(for: key) {
            if style.shape == .dashboard(.card) {
                return try DashboardBodyAsset.card.mesh(cardSize: size)
            }
            return try RealityGeometry.mesh(shape: style.shape, size: size, depth: style.depth)
        }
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
    var items: [UUID: Item] = [:]
    private var childIDs: [UUID: Set<UUID>] = [:]
    private var faces: [UUID: (CGImage, ModelEntity, CGSize)] = [:]
    var turnTimes: [UUID: Double] = [:]
    struct Slide {
        var from: Float
        var to: Float
        var elapsed: Double = 0
    }
    var slides: [UUID: Slide] = [:]
    struct RingMotion {
        let mesh: MeshResource
        let from: Double
        let to: Double
        var elapsed = 0.0
        var fraction: Double {
            let t = min(1, elapsed / 1.2)
            return from + (to - from) * t * t * (3 - 2 * t)
        }
    }
    var rings: [UUID: RingMotion] = [:]
    var ringDisplayedFractions: [UUID: Double] = [:]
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
        turnTimes.removeValue(forKey: id)
        rings.removeValue(forKey: id)
        ringDisplayedFractions.removeValue(forKey: id)
        slides.removeValue(forKey: id)
        retireClockIfIdle()
        if let parent = items[id]?.style.parentID { unlink(id, from: parent) }
        items.removeValue(forKey: id)?.entity.removeFromParent(); anchors.removeValue(forKey: id); faces.removeValue(forKey: id)
    }
    private func unlink(_ child: UUID, from parent: UUID) {
        childIDs[parent]?.remove(child)
        if childIDs[parent]?.isEmpty == true { childIDs.removeValue(forKey: parent) }
    }

    func update(_ id: UUID, frame: CGRect, visible: CGRect, style: RealitySurfaceStyle) {
        var frame = frame
        // AppKit conversions introduce sub-ULP extent changes during translation.
        // Preserve true subpixel positions and compare sizes at the renderer's precision.
        frame.size = CGSize(width: CGFloat(Float(frame.width)), height: CGFloat(Float(frame.height)))
        var visible = visible
        if let viewportID = style.viewportID {
            guard let viewport = viewports[viewportID]?.view, let stage, viewport.window === stage.window else {
                items[id]?.entity.isEnabled = false; return
            }
            visible = visible.intersection(viewport.convert(viewport.bounds, to: stage))
        }
        guard frame.width.isFinite, frame.height.isFinite, frame.width > 0, frame.height > 0,
              !visible.isNull, visible.width > 0, visible.height > 0 else {
            items[id]?.entity.isEnabled = false; return
        }
        let intersection = frame.intersection(visible)
        guard !intersection.isEmpty else { items[id]?.entity.isEnabled = false; return }
        let useLocalClip = RealityViewportClip.supported && style.viewportID != nil && style.parentID == nil
        var clipped = useLocalClip || style.angle != 0 || style.tilt != 0 ? frame : intersection
        clipped.size = CGSize(width: CGFloat(Float(clipped.width)), height: CGFloat(Float(clipped.height)))
        let localClip = useLocalClip && intersection != frame
            ? intersection.offsetBy(dx: -frame.minX, dy: -frame.minY) : nil
        let previous = items[id]
        let entity = previous?.entity ?? ModelEntity()
        if localClip != previous?.localClip {
            if let localClip {
                RealityViewportClip.apply(localClip, in: CGRect(origin: .zero, size: frame.size), to: entity)
            } else { RealityViewportClip.clear(entity) }
        }
        if var existing = previous, existing.frame.size == clipped.size, existing.style == style {
            let moved = existing.frame.origin != clipped.origin
            existing.frame = clipped
            existing.localClip = localClip
            if moved || previous?.localClip != localClip { items[id] = existing }
            entity.isEnabled = style.visible
            if moved || style.parentID != nil { place(id) }
            if moved { placeChildren(of: id) }
            return
        }
        if previous == nil { entity.name = "surface-" + id.uuidString }
        let geometryChanged = previous?.frame.size != clipped.size || !style.shape.sharesGeometry(with: previous?.style.shape) || previous?.style.depth != style.depth
        let selectionChanged = previous?.style.selected != style.selected
        if geometryChanged || (selectionChanged && style.shape.isNavigationSymbol) {
            if style.shape == .group { entity.model = nil }
            else if case .glyph(let asset) = style.shape {
                do {
                    let glyph = try asset.instance(size: clipped.size, depth: style.depth, material: material(style), fit: true)
                    entity.children.removeAll()
                    entity.addChild(glyph)
                } catch { NSLog("Control asset %@: %@", asset.rawValue, String(describing: error)); return }
            } else if style.switchOn != nil {
                guard let track = try? ControlAsset.switchTrack.instance(size: clipped.size, depth: style.depth, material: material(style)) else { return }
                entity.findEntity(named: ControlAsset.switchTrack.rawValue)?.removeFromParent()
                entity.addChild(track)
            } else if case .symbol(let symbol) = style.shape {
                entity.model = nil
                entity.children.removeAll()
                do {
                    let asset = try RealityNavigationAssets.load(symbol, selected: style.selected)
                    asset.scale = SIMD3<Float>(repeating: Float(min(clipped.width,clipped.height)) / 2000)
                    // Center the model itself. Book pages and recessed details
                    // need not have their authored origin at the visual midpoint.
                    asset.position -= asset.visualBounds(relativeTo: nil).center
                    entity.addChild(asset)
                } catch {
                    // This is a packaging fault, not a silent flat-icon fallback.
                    NSLog("v2rayM navigation asset %@ could not load: %@", symbol.rawValue, String(describing: error))
                    entity.isEnabled = false; return
                }
            } else if case .dashboard(let body) = style.shape {
                do {
                    let shell: Entity
                    if body == .card {
                        guard let materials = DashboardBodyAsset.cardMaterials else { throw CocoaError(.fileReadCorruptFile) }
                        shell = ModelEntity(mesh: try mesh(for: style, size: clipped.size), materials: materials)
                    } else {
                        shell = try body.load()
                    }
                    shell.name = "dashboard-shell"
                    shell.scale = [Float(clipped.width)/1000, Float(clipped.height)/1000, style.depth/1000]
                    entity.findEntity(named: "dashboard-shell")?.removeFromParent()
                    entity.addChild(shell)
                } catch {
                    NSLog("Dashboard asset %@: %@", body.rawValue, String(describing: error))
                    entity.isEnabled = false; return
                }
            } else {
                guard let mesh = try? self.mesh(for: style, size: clipped.size) else {
                    entity.isEnabled = false; return
                }
                if style.rowOffset != nil {
                    let pivot = (entity.findEntity(named: "row-pivot") as? ModelEntity) ?? ModelEntity()
                    pivot.name = "row-pivot"
                    pivot.model = ModelComponent(mesh: mesh, materials: [material(style)])
                    if pivot.parent == nil { entity.addChild(pivot) }
                } else {
                    if case .cardPanel = style.shape, let satin = DashboardBodyAsset.cardFace {
                        entity.model = ModelComponent(mesh: mesh, materials: [material(style), satin])
                    } else if case .shadow = style.shape {
                        var shadow = UnlitMaterial(color: .black)
                        shadow.blending = .transparent(opacity: .init(floatLiteral: 0.24))
                        entity.model = ModelComponent(mesh: mesh, materials: [shadow])
                    } else if style.level < 0 || style.shape == .panel(0) {
                        entity.model = ModelComponent(mesh: mesh, materials: [Self.flatMaterial(style.color)])
                    } else { entity.model = ModelComponent(mesh: mesh, materials: [material(style)]) }
                }
            }
            meshBuilds += 1
        } else if previous?.style.color != style.color || previous?.style.highlighted != style.highlighted || previous?.style.enabled != style.enabled {
            if case .glyph(let asset) = style.shape {
                (entity.findEntity(named: asset.rawValue) as? ModelEntity)?.model?.materials = [material(style)]
            } else if case .cardPanel = style.shape, let satin = DashboardBodyAsset.cardFace {
                entity.model?.materials = [material(style), satin]
            } else { entity.model?.materials = [material(style)] }
        }
        if case .ring(let fraction) = style.shape, let mesh = entity.model?.mesh {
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
                RealityRingMesh.reveal(held, on: mesh)
                retireClockIfIdle()
            } else if !style.animatesRing || stage == nil {
                rings.removeValue(forKey: id)
                ringDisplayedFractions[id] = fraction
                RealityRingMesh.reveal(fraction, on: mesh)
                retireClockIfIdle()
            } else if previous == nil {
                if fraction > 0 {
                    // A dashboard can become visible with traffic already sampled.
                    // Animate that first nonzero reading from an empty ring too.
                    rings[id] = RingMotion(mesh: mesh, from: 0, to: fraction)
                    ringDisplayedFractions[id] = 0
                    RealityRingMesh.reveal(0, on: mesh)
                    startMotionClock()
                } else {
                    rings.removeValue(forKey: id)
                    ringDisplayedFractions[id] = 0
                    RealityRingMesh.reveal(0, on: mesh)
                    retireClockIfIdle()
                }
            } else if geometryChanged {
                let current = rings[id]?.fraction ?? ringDisplayedFractions[id] ?? fraction
                if abs(current - fraction) > 1e-6 {
                    rings[id] = RingMotion(mesh: mesh, from: current, to: fraction)
                    ringDisplayedFractions[id] = current
                    RealityRingMesh.reveal(current, on: mesh)
                    startMotionClock()
                } else {
                    rings.removeValue(forKey: id)
                    ringDisplayedFractions[id] = fraction
                    RealityRingMesh.reveal(fraction, on: mesh)
                    retireClockIfIdle()
                }
            } else {
                let previousFraction: Double
                if case .ring(let oldFraction) = previous?.style.shape { previousFraction = oldFraction }
                else { previousFraction = fraction }
                let current = rings[id]?.fraction ?? ringDisplayedFractions[id] ?? previousFraction
                if abs(current - fraction) > 1e-6 {
                    rings[id] = RingMotion(mesh: mesh, from: current, to: fraction)
                    ringDisplayedFractions[id] = current
                    startMotionClock()
                } else if rings[id] != nil {
                    rings.removeValue(forKey: id)
                    ringDisplayedFractions[id] = fraction
                    RealityRingMesh.reveal(fraction, on: mesh)
                    retireClockIfIdle()
                } else {
                    ringDisplayedFractions[id] = fraction
                }
            }
        }
        if style.shape == .dashboard(.titleBar),
           geometryChanged || selectionChanged || previous?.style.highlighted != style.highlighted,
           let shell = entity.findEntity(named: "dashboard-shell") {
            let tone = style.selected ? DashboardTheme.selectedPanel : style.highlighted ? DashboardTheme.line : DashboardTheme.raised
            func applyFace(_ part: Entity) {
                if let model = part as? ModelEntity, var component = model.model, component.materials.count >= 5 {
                    component.materials[4] = Self.flatMaterial(NSColor(tone))
                    model.model = component
                }
                for child in part.children { applyFace(child) }
            }
            applyFace(shell)
        }
        if style.faceScale != (previous?.style.faceScale ?? 1) {
            entity.scale = SIMD3(repeating: Float(style.faceScale))
        }
        entity.isEnabled = style.visible
        if case .symbol = style.shape, !style.allowsFlip || !style.enabled {
            turnTimes.removeValue(forKey: id)
            retireClockIfIdle()
        }
        if turnTimes[id] == nil && style.rowOffset == nil { entity.orientation = Self.orientation(style) }
        if previous?.style.parentID != style.parentID {
            if let parent = previous?.style.parentID { unlink(id, from: parent) }
            if let parent = style.parentID { childIDs[parent, default: []].insert(id) }
        }
        items[id] = Item(frame: clipped, localClip: localClip, style: style, entity: entity)
        place(id)
        if let fraction = style.progress { entity.updateProgress(width: clipped.width, fraction: fraction, offset: style.progressOffset) }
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
    private static func flatMaterial(_ color: NSColor) -> UnlitMaterial {
        var material = UnlitMaterial(applyPostProcessToneMap: false)
        material.color = .init(tint: color)
        return material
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

    func setFace(_ image: CGImage, for id: UUID) {
        guard let item = items[id] else { return }
        if faces[id]?.0 === image, faces[id]?.2 == item.frame.size { return }
        guard let texture = try? TextureResource(image: image, options: .init(semantic: .color)) else { return }
        var material = UnlitMaterial()
        material.color = .init(tint: .white, texture: .init(texture))
        material.blending = .transparent(opacity: .init(floatLiteral: 1))
        let face = faces[id]?.1 ?? ModelEntity()
        face.model = ModelComponent(mesh: .generatePlane(width: Float(item.frame.width) / 1000,
                                                         height: Float(item.frame.height) / 1000), materials: [material])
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
