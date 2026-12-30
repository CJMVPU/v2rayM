import AppKit
import RealityKit

enum TitleBarGeometry {
    static let sideMargin: CGFloat = 8
    static let topMargin: CGFloat = 5
    static let height: CGFloat = 26
    static let cornerRadius: CGFloat = 6
    static let width: Float = 860 - 2 * Float(sideMargin)
}

/// Normalized, bevelled shells. Scaling the mesh leaves child content in points.
enum DashboardBodyAsset: String, CaseIterable {
    case dial, card, titleBar

    var thickness: Float { self == .dial ? 18 : 12 }

    // Intersect a ray from the card center with its inset, rounded face.
    // This lets the bevel end on an even border without shifting the depth edges.
    private static func insetFacePoint(on ray: SIMD2<Float>, halfSize: SIMD2<Float>, radius: Float) -> SIMD2<Float> {
        let p = simd_abs(ray)
        let scale = min(halfSize.x / p.x, halfSize.y / p.y)
        let corner = halfSize - radius
        let edge = p * scale
        if edge.x <= corner.x || edge.y <= corner.y || radius == 0 { return ray * scale }
        let a = simd_dot(p, p)
        let b = simd_dot(p, corner)
        let cross = p.x * corner.y - p.y * corner.x
        return ray * ((b + sqrt(max(0, a * radius * radius - cross * cross))) / a)
    }

    @MainActor func mesh(cardSize: CGSize = CGSize(width: 280, height: 170)) throws -> MeshResource {
        let radiusInPoints = Float(TitleBarGeometry.cornerRadius)
        let stripRadius = SIMD2(radiusInPoints / TitleBarGeometry.width, radiusInPoints / Float(TitleBarGeometry.height))
        let cardDimensions = SIMD2(Float(cardSize.width), Float(cardSize.height))
        let shortSide = min(cardDimensions.x, cardDimensions.y)
        let cornerSigns: [SIMD2<Float>] = [[1,1],[-1,1],[-1,-1],[1,-1]]
        let cornerSteps = 10
        let contour: [SIMD2<Float>]
        switch self {
        case .dial:
            contour = (0..<128).map {
                let angle = Float($0) * 2 * .pi / 128
                return SIMD2(cos(angle), sin(angle)) * 0.5
            }
        case .card, .titleBar:
            let radius = self == .titleBar ? stripRadius : SIMD2<Float>(repeating: min(8, shortSide / 2)) / cardDimensions
            contour = (0..<4).flatMap { corner in
                (0...cornerSteps).map { step in
                    let angle = (Float(corner) + Float(step) / Float(cornerSteps)) * .pi / 2
                    return cornerSigns[corner] * (0.5 - radius) + SIMD2(cos(angle), sin(angle)) * radius
                }
            }
        }
        // The dial has a raised lip surrounding a shallow recessed face.
        let rings: [(scale: Float, depth: Float)]
        switch self {
        case .dial: rings = [(0.993,-0.5),(1,-0.38),(1,0.22),(0.994,0.50),(0.984,0.41)]
        case .card: rings = [(1,-0.5),(1,-0.37),(1,0.24),(0.998,0.44),(1,0.50)]
        case .titleBar: rings = [(0.993,-0.5),(1,-0.36),(1,0.30),(0.997,0.45),(0.991,0.50)]
        }
        // Both solids use the dial's original 936-point projection distance.
        let distance: Float = 936 / thickness
        let projectedScales = rings.map { ring in
            ring.scale * distance / (distance - (rings[4].depth - ring.depth))
        }
        // Fit all dial contours inside its existing circular layout and hit target.
        let outerScale = self == .dial ? projectedScales.max() ?? 1 : 1
        let rearScale = projectedScales[0]
        let cardRim = min(shortSide * 0.1, max(2, max(cardDimensions.x, cardDimensions.y) * (rearScale - projectedScales[3]) / 2 + 0.25))
        var vertices: [SIMD3<Float>] = [], indices: [UInt32] = [], surfaces: [UInt32] = []
        func point(_ index: Int, _ layer: Int) -> SIMD3<Float> {
            let ring = rings[layer]
            var xy = contour[index] * ring.scale
            if self == .titleBar {
                let inset: [Float] = [0.55, 0, 0, 0.25, 0.65]
                let corner = SIMD2<Float>(contour[index].x < 0 ? -1 : 1, contour[index].y < 0 ? -1 : 1)
                let centre = corner * (0.5 - stripRadius)
                xy = centre + (contour[index] - centre) * (1 - inset[layer] / radiusInPoints)
            } else {
                xy = contour[index] * (projectedScales[layer] / outerScale)
                if self == .card && layer == rings.count - 1 {
                    let halfSize = cardDimensions * (rearScale / 2) - cardRim
                    let radius = max(0, min(8, shortSide / 2) * rearScale - cardRim)
                    xy = Self.insetFacePoint(on: xy * cardDimensions, halfSize: halfSize, radius: radius) / cardDimensions
                }
            }
            return [xy.x, xy.y, ring.depth]
        }
        func triangle(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ material: UInt32) {
            guard simd_length_squared(simd_cross(b-a,c-a)) > 1e-20 else { return }
            let i = UInt32(vertices.count)
            vertices += [a,b,c]; indices += [i,i+1,i+2]; surfaces.append(material)
        }
        for i in contour.indices {
            let j = (i+1) % contour.count
            for k in 0..<4 {
                triangle(point(i,k),point(j,k),point(j,k+1),UInt32(k))
                triangle(point(i,k),point(j,k+1),point(i,k+1),UInt32(k))
            }
            triangle([0,0,rings[4].depth],point(i,4),point(j,4),4)
            triangle([0,0,rings[0].depth],point(j,0),point(i,0),0)
        }
        var mesh = MeshDescriptor(name: rawValue)
        mesh.textureCoordinates = .init(vertices.map { [$0.x + 0.5, $0.y + 0.5] })
        mesh.positions = .init(vertices); mesh.primitives = .triangles(indices); mesh.materials = .perFace(surfaces)
        return try MeshResource.generate(from: [mesh])
    }

    #if !SWIFT_PACKAGE
    @MainActor func build() throws -> ModelEntity {
        let tones: [CGFloat]
        switch self {
        case .dial: tones = [0.070, 0.105, 0.235, 0.155, 0.12]
        case .card: tones = [0.065, 0.090, 0.150, 0.115, 0.12]
        case .titleBar: tones = [0.055, 0.085, 0.13, 0.16, 0.12]
        }
        var materials: [any Material] = tones.map { SimpleMaterial(color: NSColor(white: $0, alpha: 1), roughness: 0.78, isMetallic: false) }
        if self != .titleBar {
            // Bake broad reflected light across the front. UVs are continuous
            // across the triangle fan and do not stretch with the bevel depth.
            let length = 256
            var pixels = [UInt8]()
            pixels.reserveCapacity(length * length * 4)
            for y in 0..<length {
                for x in 0..<length {
                    let u = Double(x)/Double(length-1), v = Double(y)/Double(length-1)
                    let highlight = exp(-3.5 * (pow(u-0.22,2) + pow(v-0.26,2)))
                    let light = 0.70 * highlight + 0.30 * (1 - (u + v)/2)
                    let graphite = UInt8(32 + 10 * light)
                    pixels += [graphite, graphite, graphite, 255]
                }
            }
            guard let provider = CGDataProvider(data: Data(pixels) as CFData),
                  let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let image = CGImage(width: length, height: length, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: length*4, space: space, bitmapInfo: .init(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { throw CocoaError(.coderInvalidValue) }
            let texture = try TextureResource(image: image, options: .init(semantic: .color))
            var face = UnlitMaterial(applyPostProcessToneMap: false)
            face.color = .init(tint: .white, texture: .init(texture))
            materials[4] = face
        }
        return ModelEntity(mesh: try mesh(), materials: materials)
    }
    #endif

    #if SWIFT_PACKAGE
    @MainActor private static var templates: [Self: Entity] = [:]
    @MainActor static let cardMaterials: [any Material]? = {
        @MainActor func materials(in entity: Entity) -> [any Material]? {
            if let slots = (entity as? ModelEntity)?.model?.materials, slots.count >= 5 { return slots }
            return entity.children.lazy.compactMap { materials(in: $0) }.first
        }
        guard let card = try? Self.card.load() else { return nil }
        return materials(in: card)
    }()
    @MainActor static var cardFace: (any Material)? { cardMaterials?[4] }
    @MainActor func load() throws -> Entity {
        if let cached = Self.templates[self] { return cached.clone(recursive: true) }
        guard let url = Bundle.module.url(forResource: rawValue, withExtension: "reality", subdirectory: "Dashboard") else { throw CocoaError(.fileNoSuchFile) }
        let cached = try Entity.load(contentsOf: url)
        Self.templates[self] = cached
        return cached.clone(recursive: true)
    }
    #endif
}
