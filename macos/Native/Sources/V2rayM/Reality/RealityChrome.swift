import AppKit
import RealityKit
import SwiftUI

/// A fitted instance shares its immutable mesh with every other occurrence.
/// Scale the visual child, leaving its anchor and input coordinates in metres.
@MainActor extension ControlAsset {
    func instance(size: CGSize, depth: Float, material: SimpleMaterial, fit: Bool = false) throws -> ModelEntity {
        let resource = try mesh()
        let entity = ModelEntity(mesh: resource, materials: [material])
        let extent = resource.bounds.extents
        let x = Float(size.width) / (1000 * extent.x), y = Float(size.height) / (1000 * extent.y)
        entity.scale = [fit ? min(x,y) : x, fit ? min(x,y) : y, depth / (1000 * extent.z)]
        entity.position = -resource.bounds.center * entity.scale
        entity.name = rawValue
        return entity
    }
}

struct RealityGlyph: View {
    let asset: ControlAsset
    var size: CGFloat = 14
    var color: Color = DashboardTheme.text
    var level: Float = 82
    @Environment(\.isEnabled) private var enabled
    @Environment(\.realityParentSurface) private var parent
    var body: some View {
        GeometryReader { proxy in
            let local = parent.map { proxy.frame(in: .named($0)) }
            let point = local.map { CGPoint(x: $0.midX, y: $0.midY) }
            RealitySurface(style: .init(shape: .glyph(asset), color: NSColor(color), depth: 1.6,
                level: level, enabled: enabled, facePoint: point))
        }.frame(width: size, height: size)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct RealityLabel: View {
    let title: String
    let asset: ControlAsset
    var color: Color = DashboardTheme.text
    var body: some View {
        HStack(spacing: 6) {
            RealityGlyph(asset: asset, color: color)
            Text(title)
        }
    }
}

extension View {
    /// Track the native viewport independently, so the offset shadow is clipped
    /// together with the card on both axes while settings scroll.
    func realityCard(radius: CGFloat = 10, depth: Float = 5, level: Float = 10, edge: Color = DashboardTheme.panel) -> some View {
        self.realitySurface(.init(shape: .cardPanel(radius), color: NSColor(edge),
                                  depth: depth, level: level))
            .background { RealityContactShadow(radius: radius, level: level - depth/2 - 0.35) }
    }
    func realityField(highlighted: Bool = false, enabled: Bool = true) -> some View {
        realitySurface(.init(shape: .well(5), color: NSColor(DashboardTheme.well), depth: 2, level: 22, highlighted: highlighted, enabled: enabled))
    }
}

struct RealityContactShadow: View {
    let radius: CGFloat
    let level: Float
    var angle: Double = 0
    var body: some View {
        RealitySurface(style: .init(shape: .shadow(radius), depth: 0.25, level: level, angle: angle))
            .offset(x: 1.5, y: 2).allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// A native menu owns keyboard tracking, type selection and accessibility.
/// Only the closed control's text and model are drawn inside the main window.
struct RealityMenuLabel: View {
    let title: String
    let highlighted: Bool
    var enabled = true
    var body: some View {
        HStack(spacing: 8) {
            Text(title).lineLimit(1)
                .foregroundStyle(enabled ? DashboardTheme.text : DashboardTheme.muted)
            RealityGlyph(asset: .down, size: 9, color: enabled ? DashboardTheme.text : DashboardTheme.muted)
        }
        .padding(.horizontal, 7).padding(.vertical, 3)
        .opacity(enabled ? 1 : 0.55)
        .realityField(highlighted: highlighted)
    }
}

struct RealityChoice<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let values: [Value]
    let name: (Value) -> String
    var body: some View {
        RealityMenuButton(title: title, caption: name(selection), values: values,
                          selected: selection, name: name) { selection = $0 }
    }
}

struct RealityMenuButton<Value: Hashable>: View {
    let title: String
    let caption: String
    let values: [Value]
    var selected: Value?
    let name: (Value) -> String
    let activate: (Value) -> Void
    @Environment(\.isEnabled) private var enabled
    @State private var hovered = false
    private var active: Bool { enabled && !values.isEmpty }
    var body: some View {
        RealityMenuLabel(title: caption, highlighted: hovered && active, enabled: active).fixedSize()
            .accessibilityHidden(true)
            .overlay {
                NativePopup(label: title, caption: caption, values: values, selected: selected,
                            titles: values.map(name), activate: activate)
            }
            .onHover { hovered = $0 && active }
            .onChange(of: active) { _, on in if !on { hovered = false } }
    }
}

private struct NativePopup<Value: Hashable>: NSViewRepresentable {
    let label: String
    let caption: String
    let values: [Value]
    let selected: Value?
    let titles: [String]
    let activate: (Value) -> Void
    @Environment(\.isEnabled) private var enabled
    final class Button: NSPopUpButton {
        var pick: ((Int) -> Void)?
        override func draw(_ dirtyRect: NSRect) {}
        @objc func picked() { pick?(indexOfSelectedItem) }
    }
    func makeNSView(context: Context) -> Button {
        let button = Button(frame: .zero, pullsDown: false)
        button.isBordered = false
        button.target = button; button.action = #selector(Button.picked)
        button.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return button
    }
    func updateNSView(_ button: Button, context: Context) {
        if button.itemTitles != titles {
            button.removeAllItems()
            // Adding distinct menu items allows duplicate display names.
            for title in titles { button.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: "")) }
        }
        button.selectItem(at: selected.flatMap { values.firstIndex(of: $0) } ?? -1)
        button.isEnabled = enabled && !values.isEmpty
        button.setAccessibilityLabel(label)
        button.setAccessibilityValue(caption)
        button.pick = { index in if values.indices.contains(index) { activate(values[index]) } }
    }
}

struct RealitySegments: View {
    let title: String
    @Binding var selection: String
    let options: [String]
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                let isSelected = selection == option
                Button { selection = option } label: {
                    Text(option)
                        .foregroundStyle(isSelected ? DashboardTheme.accent : DashboardTheme.muted)
                        .frame(maxWidth: .infinity).padding(.vertical, 3)
                        .realitySurface(.init(shape: .panel(4), color: NSColor(isSelected ? DashboardTheme.selectedPanel : DashboardTheme.panel),
                                              depth: 2, level: 26, enabled: enabled))
                }.buttonStyle(HoverButtonStyle(plain: true))
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }.padding(2).realityField(enabled: enabled)
        .onMoveCommand { direction in
            guard enabled, let index = options.firstIndex(of: selection) else { return }
            if direction == .left && index > 0 { selection = options[index-1] }
            if direction == .right && index+1 < options.count { selection = options[index+1] }
        }.accessibilityElement(children: .contain).accessibilityLabel(title)
    }
}

struct RealityProgressTrack: View {
    /// A nil fraction denotes indeterminate activity; zero retains an empty track.
    var fraction: Double?
    var tint: Color = DashboardTheme.accent
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.dashboardMotionEnabled) private var motion
    private static let trackWellColor = NSColor(srgbRed: 0.055, green: 0.058, blue: 0.066, alpha: 1)
    var body: some View {
        Color.clear.realitySurface(.init(
            shape: .well(3),
            color: Self.trackWellColor,
            depth: 2.0,
            level: 24,
            progress: fraction ?? 0,
            progressIndeterminate: fraction == nil,
            progressColor: NSColor(tint),
            progressAnimated: !reduced && motion
        ))
        .frame(height: 6)
        .accessibilityElement(children: .ignore).accessibilityLabel("更新进度")
        .accessibilityValue(fraction.map { "\(Int(min(1,max(0,$0))*100))%" } ?? "正在处理")
    }
}

struct RealityBusyIndicator: View {
    var body: some View {
        RealityProgressTrack(fraction: nil).frame(width: 16)
            .accessibilityLabel("正在处理")
    }
}

struct RealityLoadingPlaceholder: View {
    var title: String = "正在加载…"
    var body: some View {
        VStack(spacing: 10) {
            RealityProgressTrack(fraction: nil).frame(width: 140)
            Text(title).font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

@MainActor private enum ProgressCapsuleResources {
    private struct ColorKey: Hashable {
        let r, g, b, a: UInt16
        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            func q(_ v: CGFloat) -> UInt16 { UInt16(min(65535, max(0, (v * 65535).rounded()))) }
            r = q(srgb.redComponent); g = q(srgb.greenComponent)
            b = q(srgb.blueComponent); a = q(srgb.alphaComponent)
        }
    }
    static let capMesh = MeshResource.generateSphere(radius: 1)
    static let rodMesh = MeshResource.generateCylinder(height: 1, radius: 1)
    private static var fillMaterials: [ColorKey: PhysicallyBasedMaterial] = [:]
    private static var glowMaterials: [ColorKey: UnlitMaterial] = [:]

    static func fillMaterial(for color: NSColor) -> PhysicallyBasedMaterial {
        let key = ColorKey(color)
        if let cached = fillMaterials[key] { return cached }
        let srgb = color.usingColorSpace(.sRGB) ?? color
        var material = PhysicallyBasedMaterial()
        material.baseColor = .init(tint: srgb)
        material.roughness = .init(floatLiteral: 0.26)
        material.metallic = .init(floatLiteral: 0.06)
        material.emissiveColor = .init(color: srgb)
        material.emissiveIntensity = 0.42
        fillMaterials[key] = material
        return material
    }

    static func glowMaterial(for color: NSColor) -> UnlitMaterial {
        let key = ColorKey(color)
        if let cached = glowMaterials[key] { return cached }
        let srgb = color.usingColorSpace(.sRGB) ?? color
        let bright = srgb.blended(withFraction: 0.68, of: .white) ?? srgb
        var material = UnlitMaterial(applyPostProcessToneMap: false)
        material.color = .init(tint: bright)
        material.blending = .transparent(opacity: .init(floatLiteral: 0.55))
        glowMaterials[key] = material
        return material
    }
}

@MainActor extension ModelEntity {
    func renderProgressBar(width: CGFloat, height: CGFloat, start: Double, span: Double, color: NSColor, active: Bool) {
        let container: ModelEntity
        if let existing = findEntity(named: ControlAsset.progressFill.rawValue) as? ModelEntity {
            container = existing
        } else {
            container = ModelEntity()
            container.name = ControlAsset.progressFill.rawValue
            let leftCap = ModelEntity(mesh: ProgressCapsuleResources.capMesh, materials: [])
            leftCap.name = "left-cap"
            let body = ModelEntity(mesh: ProgressCapsuleResources.rodMesh, materials: [])
            body.name = "body"
            body.orientation = simd_quatf(angle: .pi / 2, axis: [0, 0, 1])
            let rightCap = ModelEntity(mesh: ProgressCapsuleResources.capMesh, materials: [])
            rightCap.name = "right-cap"
            let glow = ModelEntity(mesh: ProgressCapsuleResources.capMesh, materials: [])
            glow.name = "leading-glow"
            container.addChild(leftCap)
            container.addChild(body)
            container.addChild(rightCap)
            container.addChild(glow)
            addChild(container)
        }
        let inset = min(3.0, width * 0.14)
        let available = max(0, Float(width - inset) / 1000)
        let clampedStart = min(1, max(0, start))
        let clampedSpan = min(1 - clampedStart, max(0, span))
        let length = available * Float(clampedSpan)
        guard length > 1e-6 else {
            container.isEnabled = false
            return
        }
        container.isEnabled = true
        let r = min(Float(max(2.2, height - 2.2)) / 2000, available / 2)
        let zRadius = r * 0.68
        container.position = [0, 0, 0.0005 + zRadius * 0.58]
        let leftX = -available / 2 + available * Float(clampedStart)
        let rightX = leftX + length
        let fillMat = ProgressCapsuleResources.fillMaterial(for: color)
        let leftCap = container.findEntity(named: "left-cap") as? ModelEntity
        let body = container.findEntity(named: "body") as? ModelEntity
        let rightCap = container.findEntity(named: "right-cap") as? ModelEntity
        let glow = container.findEntity(named: "leading-glow") as? ModelEntity
        leftCap?.model?.materials = [fillMat]
        body?.model?.materials = [fillMat]
        rightCap?.model?.materials = [fillMat]
        if length <= 2 * r {
            leftCap?.isEnabled = true
            leftCap?.scale = [length / 2, r, zRadius]
            leftCap?.position = [(leftX + rightX) / 2, 0, 0]
            body?.isEnabled = false
            rightCap?.isEnabled = false
        } else {
            let mid = length - 2 * r
            leftCap?.isEnabled = true
            leftCap?.scale = [r, r, zRadius]
            leftCap?.position = [leftX + r, 0, 0]
            body?.isEnabled = true
            body?.scale = [r, mid, zRadius]
            body?.position = [(leftX + rightX) / 2, 0, 0]
            rightCap?.isEnabled = true
            rightCap?.scale = [r, r, zRadius]
            rightCap?.position = [rightX - r, 0, 0]
        }
        let showGlow = active && length > 3.0 * r
        glow?.isEnabled = showGlow
        if showGlow {
            glow?.model?.materials = [ProgressCapsuleResources.glowMaterial(for: color)]
            let glowHalfX = min(r * 2.2, (length - 2 * r) * 0.32)
            glow?.scale = [glowHalfX, r * 0.52, zRadius * 0.45]
            glow?.position = [rightX - r - glowHalfX * 0.85, 0, zRadius * 0.58]
        }
    }
}
