import Combine
import AppKit
import SwiftUI
import RealityKit

extension RealityWindowScene {
    func cancelNavigationAnimations() {
        for id in turnTimes.keys {
            if let item = items[id] { item.entity.orientation = Self.orientation(item.style) }
        }
        for (id, slide) in slides { drawSwitch(id, progress: slide.to) }
        // Freeze active rings at their currently displayed angle rather than snapping
        // to the target so foreground return can smoothly bridge from the stopped point.
        for (id, ring) in rings {
            let stopped = ring.fraction
            ringDisplayedFractions[id] = stopped
            RealityRingMesh.reveal(stopped, on: ring.mesh)
        }
        rings.removeAll()
        slides.removeAll()
        turnTimes.removeAll()
        retireClockIfIdle()
    }

    func resumePausedRings() {
        guard stage?.suspended == false else { return }
        for (id, item) in items {
            guard case .ring(let target) = item.style.shape,
                  item.style.animatesRing, !item.style.pausesRing,
                  let mesh = item.entity.model?.mesh else { continue }
            let current = rings[id]?.fraction ?? ringDisplayedFractions[id] ?? target
            guard abs(current - target) > 1e-6 else { continue }
            rings[id] = RingMotion(mesh: mesh, from: current, to: target)
            ringDisplayedFractions[id] = current
            startMotionClock()
        }
    }

    func flipNavigation(_ id: UUID) {
        guard turnTimes[id] == nil, stage?.suspended == false else { return }
        turnTimes[id] = 0
        startMotionClock()
    }

    func startMotionClock() {
        guard motionSubscription == nil, let stage else { return }
        motionSubscription = stage.renderer.scene.subscribe(to: SceneEvents.Update.self) { [weak self] event in
            MainActor.assumeIsolated { self?.advanceMotion(by: event.deltaTime) }
        }
    }

    func retireClockIfIdle() {
        if turnTimes.isEmpty && slides.isEmpty && rings.isEmpty {
            motionSubscription?.cancel()
            motionSubscription = nil
        }
    }

    /// Advance only on render updates. A delayed frame during a page switch
    /// must not consume the entire animation before the next pose is drawn.
    func advanceMotion(by delta: Double) {
        let step = min(1.0/30.0, max(0, delta))
        for (id, var ring) in rings {
            ring.elapsed += max(0, delta)
            let value = ring.fraction
            ringDisplayedFractions[id] = value
            RealityRingMesh.reveal(value, on: ring.mesh)
            if ring.elapsed >= 1.2 {
                ringDisplayedFractions[id] = ring.to
                rings.removeValue(forKey: id)
            } else {
                rings[id] = ring
            }
        }
        for (id, elapsed) in turnTimes {
            guard let item = items[id] else { continue }
            let next = elapsed + step
            let t = min(1, next/0.42)
            let angle = Float(2 * .pi * t * t * (3 - 2*t))
            item.entity.orientation = Self.orientation(item.style) * simd_quatf(angle: angle, axis: [0,1,0])
            if t == 1 { turnTimes.removeValue(forKey: id) }
            else { turnTimes[id] = next }
        }
        for (id, var slide) in slides {
            slide.elapsed += step
            let t = Float(min(1, slide.elapsed/0.20))
            drawSwitch(id, progress: slide.from + (slide.to-slide.from)*t*t*(3-2*t))
            if t == 1 { slides.removeValue(forKey: id) }
            else { slides[id] = slide }
        }
        retireClockIfIdle()
    }

    func updateSwitch(_ id: UUID, on: Bool, previous: Bool?, animated: Bool) {
        guard let item = items[id] else { return }
        let target: Float = on ? 1 : 0
        if item.entity.findEntity(named: "switch-thumb") == nil {
            guard let thumb = try? ControlAsset.switchThumb.instance(size: CGSize(width: 14, height: 14), depth: 2.6,
                material: SimpleMaterial(color: NSColor(DashboardTheme.text), roughness: 0.75, isMetallic: false)) else { return }
            thumb.name = "switch-thumb"
            thumb.position.z = 0.003
            item.entity.addChild(thumb)
        }
        guard animated, stage?.suspended == false, let previous else {
            slides.removeValue(forKey: id)
            drawSwitch(id, progress: target)
            retireClockIfIdle()
            return
        }
        guard let thumb = item.entity.findEntity(named: "switch-thumb") else { return }
        let current = min(1, max(0, (thumb.position.x + 0.006)/0.012))
        if on != previous {
            slides[id] = Slide(from: current, to: target)
            startMotionClock()
        }
        drawSwitch(id, progress: slides[id] == nil ? target : current)
    }

    private func drawSwitch(_ id: UUID, progress: Float) {
        guard let item = items[id] else { return }
        item.entity.findEntity(named: "switch-thumb")?.position.x = -0.006 + 0.012 * progress
        let off = NSColor(DashboardTheme.line)
        var style = item.style
        style.color = off.blended(withFraction: CGFloat(progress), of: NSColor(DashboardTheme.accent)) ?? off
        // Only steady-state endpoints belong in the shared material cache; single-frame
        // blend intermediates must not evict static surface materials.
        let trackMaterial = (progress <= 0 || progress >= 1) ? material(style) : Self.makeMaterial(style)
        (item.entity.findEntity(named: ControlAsset.switchTrack.rawValue) as? ModelEntity)?.model?.materials = [trackMaterial]
    }

    func turn(_ id: UUID, degrees: Float, duration: Double) {
        guard let pivot = items[id]?.entity.findEntity(named: "row-pivot"), duration == 0 || stage?.suspended != true else { return }
        var target = pivot.transform
        target.rotation = simd_quatf(angle: degrees * .pi / 180, axis: [1, 0, 0])
        if duration == 0 { pivot.stopAllAnimations(); pivot.orientation = target.rotation }
        else { pivot.move(to: target, relativeTo: pivot.parent, duration: duration, timingFunction: .easeInOut) }
    }
}
