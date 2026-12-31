import AppKit
import RealityKit

struct RealityPlotStroke {
    let path: CGPath
    let color: CGColor
    var width: CGFloat = 1.5
    var offset: CGFloat = 0
    var opacity: Float = 1
    var zOrder: Int = 0
}

/// Reuses the existing data-space curve cache, but presents clipped vector
/// ribbons as RealityKit meshes. Core Animation no longer draws the plot.
enum RealityPlotGeometry {
    static func segments(_ path: CGPath) -> [(CGPoint, CGPoint)] {
        var output: [(CGPoint, CGPoint)] = []
        var point = CGPoint.zero, start = CGPoint.zero
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            switch element.type {
            case .moveToPoint: point = element.points[0]; start = point
            case .addLineToPoint:
                output.append((point, element.points[0])); point = element.points[0]
            case .addCurveToPoint:
                let from = point, a = element.points[0], b = element.points[1], to = element.points[2]
                for i in 1...8 {
                    let t = CGFloat(i) / 8, u = 1-t
                    let next = CGPoint(x: u*u*u*from.x + 3*u*u*t*a.x + 3*u*t*t*b.x + t*t*t*to.x,
                                       y: u*u*u*from.y + 3*u*u*t*a.y + 3*u*t*t*b.y + t*t*t*to.y)
                    output.append((point,next)); point = next
                }
            case .addQuadCurveToPoint:
                let from = point, control = element.points[0], to = element.points[1]
                for i in 1...8 {
                    let t = CGFloat(i) / 8, u = 1-t
                    let next = CGPoint(x: u*u*from.x + 2*u*t*control.x + t*t*to.x,
                                       y: u*u*from.y + 2*u*t*control.y + t*t*to.y)
                    output.append((point,next)); point = next
                }
            case .closeSubpath: output.append((point,start)); point = start
            @unknown default: break
            }
        }
        return output
    }

    static func clip(_ from: CGPoint, _ to: CGPoint, size: CGSize) -> (CGPoint, CGPoint)? {
        guard from.x.isFinite, from.y.isFinite, to.x.isFinite, to.y.isFinite else { return nil }
        let dx = to.x-from.x, dy = to.y-from.y
        var lower: CGFloat = 0, upper: CGFloat = 1
        for (p,q) in [(-dx,from.x), (dx,size.width-from.x), (-dy,from.y), (dy,size.height-from.y)] {
            if p == 0 { if q < 0 { return nil }; continue }
            let r = q/p
            if p < 0 { lower = max(lower,r) } else { upper = min(upper,r) }
            if lower > upper { return nil }
        }
        return (CGPoint(x: from.x + lower*dx, y: from.y + lower*dy),
                CGPoint(x: from.x + upper*dx, y: from.y + upper*dy))
    }

    @MainActor static func mesh(_ strokes: [RealityPlotStroke], size: CGSize, clipToViewport: Bool = true) throws -> MeshResource? {
        var positions: [SIMD3<Float>] = [], indices: [UInt32] = []
        var materials: [UInt32]? = strokes.count > 1 ? [] : nil
        for (index, stroke) in strokes.enumerated() {
            appendStroke(segments: segments(stroke.path), width: stroke.width, offset: stroke.offset,
                         size: size, clipToViewport: clipToViewport, materialIndex: UInt32(index),
                         positions: &positions, indices: &indices, materials: &materials)
        }
        return try buildMesh(positions: positions, indices: indices, materials: materials)
    }

    @MainActor static func mesh(segments: [(CGPoint, CGPoint)], width: CGFloat, offset: CGFloat,
                                size: CGSize, clipToViewport: Bool = true) throws -> MeshResource? {
        var positions: [SIMD3<Float>] = [], indices: [UInt32] = []
        var materials: [UInt32]? = nil
        positions.reserveCapacity(segments.count * 6)
        indices.reserveCapacity(segments.count * 12)
        appendStroke(segments: segments, width: width, offset: offset, size: size,
                     clipToViewport: clipToViewport, materialIndex: 0,
                     positions: &positions, indices: &indices, materials: &materials)
        return try buildMesh(positions: positions, indices: indices, materials: nil)
    }

    private static func appendStroke(segments: [(CGPoint, CGPoint)], width: CGFloat, offset: CGFloat,
                                     size: CGSize, clipToViewport: Bool, materialIndex: UInt32,
                                     positions: inout [SIMD3<Float>], indices: inout [UInt32],
                                     materials: inout [UInt32]?) {
        let halfWidth = Float(width / 2)
        let halfW = size.width / 2, halfH = size.height / 2
        for (a, b) in segments {
            var from = CGPoint(x: a.x + offset, y: a.y)
            var to = CGPoint(x: b.x + offset, y: b.y)
            if clipToViewport {
                guard let endpoints = clip(from, to, size: size) else { continue }
                (from, to) = endpoints
            }
            let delta = SIMD2<Float>(Float(to.x - from.x), Float(to.y - from.y))
            let length = simd_length(delta)
            guard length > 0.00001 else { continue }
            let normal = SIMD2<Float>(-delta.y, delta.x) * halfWidth / length
            let p = SIMD2<Float>(Float(from.x - halfW), Float(halfH - from.y))
            let q = SIMD2<Float>(Float(to.x - halfW), Float(halfH - to.y))
            let n = SIMD2<Float>(normal.x, -normal.y)
            let base = UInt32(positions.count)
            // A shallow ridge retains the precise projected line width.
            let pPlus = p + n, pMinus = p - n, qPlus = q + n, qMinus = q - n
            positions.append([pPlus.x / 1000, pPlus.y / 1000, 0])
            positions.append([p.x / 1000, p.y / 1000, 0.0003])
            positions.append([pMinus.x / 1000, pMinus.y / 1000, 0])
            positions.append([qPlus.x / 1000, qPlus.y / 1000, 0])
            positions.append([q.x / 1000, q.y / 1000, 0.0003])
            positions.append([qMinus.x / 1000, qMinus.y / 1000, 0])
            indices.append(contentsOf: [base, base + 1, base + 4, base, base + 4, base + 3,
                                        base + 1, base + 2, base + 5, base + 1, base + 5, base + 4])
            if materials != nil {
                materials?.append(contentsOf: [materialIndex, materialIndex, materialIndex, materialIndex])
            }
        }
    }

    @MainActor private static func buildMesh(positions: [SIMD3<Float>], indices: [UInt32],
                                             materials: [UInt32]?) throws -> MeshResource? {
        guard !positions.isEmpty else { return nil }
        var descriptor = MeshDescriptor(name: "v2rayM-plot")
        descriptor.positions = .init(positions)
        descriptor.normals = .init(Array(repeating: SIMD3<Float>(0, 0, 1), count: positions.count))
        descriptor.primitives = .triangles(indices)
        if let materials { descriptor.materials = .perFace(materials) }
        return try MeshResource.generate(from: [descriptor])
    }
}

/// A series owns a mesh in plot coordinates. Scrolling moves its entity, while
/// new samples, tail reveal and a new vertical scale invalidate only changed paths.
@MainActor final class RealityPlotModel {
    let entity = ModelEntity()
    @MainActor private struct Series {
        let entity = ModelEntity()
        var path: CGPath?
        var cachedBounds: CGRect = .null
        var cachedSegments: [(CGPoint, CGPoint)] = []
        var width: CGFloat = 0
        var origin: CGFloat = 0
        var material: UnlitMaterial?
        var color: CGColor?
        var opacity: Float = -1
        var clipped = false
    }
    private var series: [Series] = []
    private var size = CGSize.zero

    func update(_ strokes: [RealityPlotStroke], size: CGSize) {
        let resized = self.size != size
        if resized {
            self.size = size
            let frame = CGRect(origin: .zero, size: size)
            RealityViewportClip.apply(frame, in: frame, to: entity)
        }
        while series.count > strokes.count { series.removeLast().entity.removeFromParent() }
        while series.count < strokes.count {
            let item = Series()
            entity.addChild(item.entity)
            series.append(item)
        }
        let viewport = CGRect(origin: .zero, size: size)
        for (index, stroke) in strokes.enumerated() {
            var item = series[index]
            let pathChanged = item.path != stroke.path
            if pathChanged {
                item.path = stroke.path
                item.cachedBounds = stroke.path.boundingBoxOfPath
                item.cachedSegments = RealityPlotGeometry.segments(stroke.path)
            }
            // On earlier systems, only paths crossing the viewport need CPU clipping.
            let needsClip = !RealityViewportClip.supported && !viewport.contains(item.cachedBounds
                .insetBy(dx: -stroke.width/2, dy: -stroke.width/2).offsetBy(dx: stroke.offset, dy: 0))
            // Quantize steady-state clipped rebuilds to half-point (1 Retina px) steps;
            // entity.position.x smoothly bridges subpixel translation in between.
            let clipOffsetDrifted = needsClip && abs(stroke.offset - item.origin) >= 0.5
            let rebuild = resized || pathChanged || item.width != stroke.width
                || item.clipped != needsClip || clipOffsetDrifted
            let colorChanged = item.color != stroke.color
            if colorChanged {
                let color = NSColor(cgColor: stroke.color) ?? .white
                var material = UnlitMaterial(color: color.withAlphaComponent(1))
                material.blending = .transparent(opacity: .init(floatLiteral: Float(color.alphaComponent)))
                material.faceCulling = .none
                item.material = material
                item.color = stroke.color
            }
            if rebuild {
                item.origin = stroke.offset
                item.clipped = needsClip
                item.width = stroke.width
                if let material = item.material,
                   let mesh = try? RealityPlotGeometry.mesh(segments: item.cachedSegments, width: stroke.width,
                                                            offset: stroke.offset, size: size, clipToViewport: needsClip) {
                    item.entity.model = ModelComponent(mesh: mesh, materials: [material])
                } else { item.entity.model = nil }
            } else if colorChanged, let material = item.material {
                item.entity.model?.materials = [material]
            }
            if item.opacity != stroke.opacity {
                if stroke.opacity == 1 { item.entity.components.remove(OpacityComponent.self) }
                else { item.entity.components.set(OpacityComponent(opacity: stroke.opacity)) }
                item.opacity = stroke.opacity
            }
            let x = Float(stroke.offset - item.origin) / 1000
            let z = Float(stroke.zOrder) * 0.00008
            if item.entity.position.x != x { item.entity.position.x = x }
            if item.entity.position.z != z { item.entity.position.z = z }
            series[index] = item
        }
    }
}
