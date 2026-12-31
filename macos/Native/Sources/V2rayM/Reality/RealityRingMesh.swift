import AppKit
import RealityKit
import Metal

@MainActor enum RingVisualResources {
    private struct ColorKey: Hashable {
        let r, g, b, a: UInt16
        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            func q(_ v: CGFloat) -> UInt16 { UInt16(min(65535, max(0, (v * 65535).rounded()))) }
            r = q(srgb.redComponent); g = q(srgb.greenComponent)
            b = q(srgb.blueComponent); a = q(srgb.alphaComponent)
        }
    }
    private struct GlowKey: Hashable {
        let color: ColorKey
        let moving: Bool
    }
    static let capMesh = MeshResource.generateSphere(radius: 1)
    static let tickMesh = MeshResource.generateBox(size: [1, 1, 1], cornerRadius: 0.35)
    static let tickMaterial: UnlitMaterial = {
        var mat = UnlitMaterial(applyPostProcessToneMap: false)
        mat.color = .init(tint: .white)
        mat.blending = .transparent(opacity: .init(floatLiteral: 0.22))
        return mat
    }()
    static let padMaterial: UnlitMaterial = {
        var mat = UnlitMaterial(applyPostProcessToneMap: false)
        mat.color = .init(tint: .white)
        mat.blending = .transparent(opacity: .init(floatLiteral: 0.09))
        return mat
    }()
    private static var bodyMaterials: [ColorKey: PhysicallyBasedMaterial] = [:]
    private static var seedMaterials: [ColorKey: PhysicallyBasedMaterial] = [:]
    private static var glowMaterials: [GlowKey: UnlitMaterial] = [:]

    static func ringMaterial(for color: NSColor) -> PhysicallyBasedMaterial {
        let key = ColorKey(color)
        if let cached = bodyMaterials[key] { return cached }
        let srgb = color.usingColorSpace(.sRGB) ?? color
        var material = PhysicallyBasedMaterial()
        material.baseColor = .init(tint: srgb)
        material.roughness = .init(floatLiteral: 0.28)
        material.metallic = .init(floatLiteral: 0.08)
        material.emissiveColor = .init(color: srgb)
        material.emissiveIntensity = 0.36
        bodyMaterials[key] = material
        return material
    }

    static func seedMaterial(for color: NSColor) -> PhysicallyBasedMaterial {
        let key = ColorKey(color)
        if let cached = seedMaterials[key] { return cached }
        let srgb = color.usingColorSpace(.sRGB) ?? color
        let toned = srgb.blended(withFraction: 0.22, of: NSColor(DashboardTheme.panel)) ?? srgb
        var material = PhysicallyBasedMaterial()
        material.baseColor = .init(tint: toned)
        material.roughness = .init(floatLiteral: 0.30)
        material.metallic = .init(floatLiteral: 0.06)
        material.emissiveColor = .init(color: srgb)
        material.emissiveIntensity = 0.26
        seedMaterials[key] = material
        return material
    }

    static func glowMaterial(for color: NSColor, moving: Bool) -> UnlitMaterial {
        let key = GlowKey(color: ColorKey(color), moving: moving)
        if let cached = glowMaterials[key] { return cached }
        let srgb = color.usingColorSpace(.sRGB) ?? color
        let bright = srgb.blended(withFraction: moving ? 0.68 : 0.48, of: .white) ?? srgb
        var material = UnlitMaterial(applyPostProcessToneMap: false)
        material.color = .init(tint: bright)
        material.blending = .transparent(opacity: .init(floatLiteral: moving ? 0.56 : 0.30))
        glowMaterials[key] = material
        return material
    }
}

/// The tube's buffers are immutable after construction. Only its visible index
/// range changes during a telemetry transition.
@MainActor enum RealityRingMesh {
    private struct Vertex { var position, normal: SIMD3<Float> }
    nonisolated static let segments = 1440
    private static let sides = 8

    static func metrics(for size: CGSize) -> (radius: Float, tube: Float) {
        let outer = max(0.001, Float(min(size.width, size.height)) / 2000)
        let tube = min(0.0025, outer / 2)
        return (outer - tube, tube)
    }

    static func make(size: CGSize, fraction: Double, segments: Int = RealityRingMesh.segments) throws -> MeshResource {
        let (radius, tube) = metrics(for: size)
        let outer = radius + tube
        let descriptor = LowLevelMesh.Descriptor(vertexCapacity: segments * sides,
            vertexAttributes: [.init(semantic: .position, format: .float3, offset: 0),
                               .init(semantic: .normal, format: .float3, offset: MemoryLayout<Vertex>.offset(of: \.normal)!)],
            vertexLayouts: [.init(bufferIndex: 0, bufferStride: MemoryLayout<Vertex>.stride)],
            indexCapacity: segments * sides * 6, indexType: .uint16)
        let mesh = try LowLevelMesh(descriptor: descriptor)
        let crossSection = (0..<sides).map { index in
            let angle = Float(index) * 2 * .pi / Float(sides)
            return (cos(angle), sin(angle))
        }
        mesh.withUnsafeMutableBytes(bufferIndex: 0) { bytes in
            let vertices = bytes.bindMemory(to: Vertex.self)
            for i in 0..<segments {
                let theta = Float(i) * 2 * .pi / Float(segments)
                // RealityKit's positive Y points up. Advance clockwise from six o'clock.
                let radial = SIMD3<Float>(-sin(theta), -cos(theta), 0)
                for j in 0..<sides {
                    let (radialWeight, height) = crossSection[j]
                    let normal = radial * radialWeight + SIMD3<Float>(0, 0, height)
                    vertices[i*sides+j] = Vertex(position: radial * radius + normal * tube, normal: normal)
                }
            }
        }
        mesh.withUnsafeMutableIndices { bytes in
            let indices = bytes.bindMemory(to: UInt16.self)
            for i in 0..<segments {
                for j in 0..<sides {
                    let next = (i+1) % segments, k = (j+1) % sides
                    let a = i*sides+j, b = next*sides+j, c = next*sides+k, d = i*sides+k
                    let base = a * 6
                    indices[base] = UInt16(a)
                    indices[base+1] = UInt16(c)
                    indices[base+2] = UInt16(b)
                    indices[base+3] = UInt16(a)
                    indices[base+4] = UInt16(d)
                    indices[base+5] = UInt16(c)
                }
            }
        }
        mesh.parts.append(.init(indexCount: visibleIndices(fraction, segments: segments), bounds: BoundingBox(
            min: [-outer,-outer,-tube], max: [outer,outer,tube])))
        return try MeshResource(from: mesh)
    }

    static func reveal(_ fraction: Double, on resource: MeshResource?) {
        guard let mesh = resource?.lowLevelMesh, var part = mesh.parts.first else { return }
        let count = visibleIndices(fraction, segments: segments)
        guard part.indexCount != count else { return }
        part.indexCount = count
        mesh.parts[0] = part
    }

    /// Synchronize 3D rounded start/end caps, 6 o'clock zero-rate seed bead,
    /// and soft leading-edge luminous highlight on a ring entity.
    static func updateDecorations(on entity: ModelEntity, size: CGSize, fraction: Double,
                                  color: NSColor, active: Bool, moving: Bool) {
        let (radius, tube) = metrics(for: size)
        let clamped = fraction.isFinite ? min(1, max(0, fraction)) : 0
        let visibleSegs = Int((clamped * Double(segments)).rounded())

        func ensureCap(_ name: String) -> ModelEntity {
            if let existing = entity.findEntity(named: name) as? ModelEntity { return existing }
            let cap = ModelEntity(mesh: RingVisualResources.capMesh, materials: [])
            cap.name = name
            entity.addChild(cap)
            return cap
        }

        let startCap = ensureCap("ring-start-cap")
        let endCap = ensureCap("ring-end-cap")
        let glow = ensureCap("ring-leading-glow")

        if visibleSegs == 0 {
            guard active else {
                startCap.isEnabled = false
                endCap.isEnabled = false
                glow.isEnabled = false
                return
            }
            // Resting seed bead at 6 o'clock when running with zero current rate.
            let seedR = tube * 0.96
            startCap.isEnabled = true
            startCap.position = [0, -radius, 0]
            startCap.scale = [seedR, seedR, seedR]
            startCap.model?.materials = [RingVisualResources.seedMaterial(for: color)]
            endCap.isEnabled = false
            glow.isEnabled = true
            glow.position = [0, -radius, tube * 0.65]
            glow.scale = [tube * 1.12, tube * 1.12, tube * 0.35]
            glow.model?.materials = [RingVisualResources.glowMaterial(for: color, moving: false)]
            return
        }

        let bodyMat = RingVisualResources.ringMaterial(for: color)
        let theta = Float(visibleSegs) / Float(segments) * 2 * .pi
        let endPos = SIMD3<Float>(-sin(theta) * radius, -cos(theta) * radius, 0)

        startCap.isEnabled = true
        startCap.position = [0, -radius, 0]
        startCap.scale = [tube, tube, tube]
        startCap.model?.materials = [bodyMat]

        endCap.isEnabled = true
        endCap.position = endPos
        endCap.scale = [tube, tube, tube]
        endCap.model?.materials = [bodyMat]

        glow.isEnabled = true
        glow.position = [endPos.x, endPos.y, tube * 0.68]
        let glowScale = moving ? tube * 1.24 : tube * 1.06
        glow.scale = [glowScale, glowScale, tube * 0.38]
        glow.model?.materials = [RingVisualResources.glowMaterial(for: color, moving: moving)]
    }

    /// Attach a subtle 6 o'clock micro anchor tick and soft base pad on the dark track.
    static func attachTrackAnchor(to entity: ModelEntity, size: CGSize) {
        let (radius, tube) = metrics(for: size)
        let anchor: Entity
        if let existing = entity.findEntity(named: "ring-track-anchor") {
            anchor = existing
        } else {
            anchor = Entity()
            anchor.name = "ring-track-anchor"
            let pad = ModelEntity(mesh: RingVisualResources.capMesh, materials: [RingVisualResources.padMaterial])
            pad.name = "ring-track-pad"
            let tick = ModelEntity(mesh: RingVisualResources.tickMesh, materials: [RingVisualResources.tickMaterial])
            tick.name = "ring-track-tick"
            anchor.addChild(pad)
            anchor.addChild(tick)
            entity.addChild(anchor)
        }
        anchor.position = [0, -radius, 0]
        if let pad = anchor.findEntity(named: "ring-track-pad") {
            pad.position = [0, 0, tube * 0.22]
            pad.scale = [tube * 1.38, tube * 1.38, tube * 0.24]
        }
        if let tick = anchor.findEntity(named: "ring-track-tick") {
            tick.position = [0, 0, tube * 0.60]
            tick.scale = [max(0.0007, tube * 0.34), tube * 2.25, max(0.0004, tube * 0.22)]
        }
    }

    private static func visibleIndices(_ fraction: Double, segments: Int) -> Int {
        let amount = fraction.isFinite ? min(1, max(0, fraction)) : 0
        return Int((amount * Double(segments)).rounded()) * sides * 6
    }
}
