import Combine
import AppKit
import SwiftUI
import RealityKit

extension RealityWindowScene {
    func cancelNavigationAnimations() {
        for id in turnTimes.keys {
            if let item = items[id] { item.entity.orientation = Self.orientation(item.style) }
        }
        for id in rowTurns.keys {
            if let pivot = items[id]?.entity.findEntity(named: "row-pivot") {
                pivot.orientation = simd_quatf(angle: 0, axis: [1, 0, 0])
            }
        }
        for (id, slide) in slides { drawSwitch(id, progress: slide.to) }
        for (id, hover) in controlHovers {
            controlHoverLevels[id] = hover.to
            drawControlHover(id, markID: hover.markID, highlight: hover.highlightColor,
                             progress: hover.to, enabled: hover.enabled)
        }
        // Freeze active rings at their currently displayed angle rather than snapping
        // to the target so foreground return can smoothly bridge from the stopped point.
        for (id, ring) in rings {
            let stopped = ring.fraction
            ringDisplayedFractions[id] = stopped
            ringResumedIDs.insert(id)
            RealityRingMesh.reveal(stopped, on: ring.mesh)
            if let item = items[id] {
                item.entity.orientation = Self.orientation(item.style)
                item.entity.scale = SIMD3(repeating: Float(item.style.faceScale))
                RealityRingMesh.updateDecorations(on: item.entity, size: item.frame.size, fraction: stopped,
                                                  color: item.style.color, active: item.style.ringActive, moving: false)
            }
        }
        for (id, item) in items {
            if case .ring = item.style.shape {
                ringResumedIDs.insert(id)
                item.entity.orientation = Self.orientation(item.style)
                item.entity.scale = SIMD3(repeating: Float(item.style.faceScale))
            }
        }
        for (id, track) in progressTracks where !track.indeterminate {
            progressDisplayed[id] = track.displayed
        }
        let faces = numberFaces.values.compactMap(\.value)
        numberFaces.removeAll()
        for face in faces { face.settle() }
        rings.removeAll()
        progressTracks.removeAll()
        slides.removeAll()
        controlHovers.removeAll()
        turnTimes.removeAll()
        rowTurns.removeAll()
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
            let fromResume = ringResumedIDs.remove(id) != nil
            rings[id] = RingMotion(mesh: mesh, from: current, to: target, fromResume: fromResume)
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
            MainActor.assumeIsolated { self?.advanceLiveMotion(by: event.deltaTime) }
        }
    }

    /// Clamp live SceneEvents.Update delta so waking ARView after a long background
    /// suspension never consumes ring or numeric transitions on the first frame.
    func advanceLiveMotion(by delta: Double) {
        advanceMotion(by: min(1.0 / 30.0, max(0, delta)))
    }

    func registerNumberFace(_ face: RealityNumberFace) {
        numberFaces[ObjectIdentifier(face)] = WeakNumberFace(face)
        startMotionClock()
    }

    func unregisterNumberFace(_ face: RealityNumberFace) {
        numberFaces.removeValue(forKey: ObjectIdentifier(face))
        retireClockIfIdle()
    }

    func retireClockIfIdle() {
        if turnTimes.isEmpty && rowTurns.isEmpty && slides.isEmpty && rings.isEmpty && progressTracks.isEmpty && controlHovers.isEmpty && numberFaces.isEmpty {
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
                if let item = items[id] {
                    item.entity.orientation = Self.orientation(item.style)
                    item.entity.scale = SIMD3(repeating: Float(item.style.faceScale))
                    RealityRingMesh.updateDecorations(on: item.entity, size: item.frame.size, fraction: ring.to,
                                                      color: item.style.color, active: item.style.ringActive, moving: false)
                }
                rings.removeValue(forKey: id)
            } else {
                if let item = items[id] {
                    RealityRingMesh.updateDecorations(on: item.entity, size: item.frame.size, fraction: value,
                                                      color: item.style.color, active: item.style.ringActive, moving: true)
                    if ring.fromResume {
                        let t = Float(min(1, max(0, ring.elapsed / 1.2)))
                        let env = sin(.pi * t) * Float(min(1, abs(ring.to - ring.from) * 2.5))
                        let warpAngle = env * 0.055 * sin(t * .pi * 2)
                        let baseScale = Float(item.style.faceScale)
                        let breathe = 1 + env * 0.016 * sin(t * .pi * 1.5)
                        item.entity.orientation = Self.orientation(item.style) * simd_quatf(angle: warpAngle, axis: simd_normalize([0.75, -0.45, 0.45]))
                        item.entity.scale = [baseScale * breathe, baseScale * (2 - breathe), baseScale]
                    }
                }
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
        for (id, var turn) in rowTurns {
            guard let pivot = items[id]?.entity.findEntity(named: "row-pivot") else {
                rowTurns.removeValue(forKey: id)
                continue
            }
            turn.elapsed += step
            pivot.orientation = simd_quatf(angle: turn.angle, axis: [1, 0, 0])
            if turn.elapsed >= turn.duration { rowTurns.removeValue(forKey: id) }
            else { rowTurns[id] = turn }
        }
        for (id, var slide) in slides {
            slide.elapsed += step
            let t = Float(min(1, slide.elapsed/0.20))
            drawSwitch(id, progress: slide.from + (slide.to-slide.from)*t*t*(3-2*t))
            if t == 1 { slides.removeValue(forKey: id) }
            else { slides[id] = slide }
        }
        for (id, var hover) in controlHovers {
            hover.elapsed += step
            let progress = hover.progress
            controlHoverLevels[id] = progress
            drawControlHover(id, markID: hover.markID, highlight: hover.highlightColor,
                             progress: progress, enabled: hover.enabled)
            if hover.elapsed >= hover.duration {
                controlHoverLevels[id] = hover.to
                controlHovers.removeValue(forKey: id)
            } else {
                controlHovers[id] = hover
            }
        }
        for (id, var track) in progressTracks {
            guard let item = items[id] else { progressTracks.removeValue(forKey: id); continue }
            if track.indeterminate {
                track.phase += step * 2.4
                let (start, span) = Self.indeterminateGeometry(phase: track.phase, width: track.width)
                item.entity.renderProgressBar(width: track.width, height: track.height,
                                              start: start, span: span, color: track.color, active: true)
                progressTracks[id] = track
            } else {
                let alpha = 1.0 - exp(-step * 11.0)
                let next = track.displayed + (track.target - track.displayed) * alpha
                let settled = abs(track.target - next) < 0.0005
                let value = settled ? track.target : next
                progressDisplayed[id] = value
                item.entity.renderProgressBar(width: track.width, height: track.height,
                                              start: 0, span: value, color: track.color,
                                              active: !settled && value < 0.999)
                if settled {
                    progressTracks.removeValue(forKey: id)
                } else {
                    track.displayed = value
                    progressTracks[id] = track
                }
            }
        }
        for (key, weakFace) in numberFaces {
            guard let face = weakFace.value else { numberFaces.removeValue(forKey: key); continue }
            if !face.advance(by: delta) { numberFaces.removeValue(forKey: key) }
        }
        retireClockIfIdle()
    }

    func setControlHover(_ id: UUID, markID: UUID, highlight: NSColor, target: Float, enabled: Bool, animated: Bool) {
        let clamped = enabled ? min(1, max(0, target)) : 0
        let current = controlHovers[id]?.progress ?? controlHoverLevels[id] ?? 0
        guard animated, stage?.suspended == false, abs(current - clamped) > 1e-4 else {
            controlHovers.removeValue(forKey: id)
            controlHoverLevels[id] = clamped
            drawControlHover(id, markID: markID, highlight: highlight, progress: clamped, enabled: enabled)
            retireClockIfIdle()
            return
        }
        let duration = clamped > current ? 0.24 : 0.18
        controlHovers[id] = ControlHover(markID: markID, highlightColor: highlight,
                                         from: current, to: clamped, duration: duration, enabled: enabled)
        controlHoverLevels[id] = current
        drawControlHover(id, markID: markID, highlight: highlight, progress: current, enabled: enabled)
        startMotionClock()
    }

    private func drawControlHover(_ id: UUID, markID: UUID, highlight: NSColor, progress: Float, enabled: Bool) {
        let level = CGFloat(enabled ? min(1, max(0, progress)) : 0)
        let steady = level <= 0 || level >= 1
        let base = NSColor(DashboardTheme.graphite)
        let color: NSColor
        if level <= 0 { color = base }
        else if level >= 1 { color = highlight }
        else { color = base.blended(withFraction: level, of: highlight) ?? base }
        if let item = items[id] {
            var style = item.style
            style.color = color
            style.highlighted = level > 0
            style.enabled = enabled
            // Only steady-state endpoints belong in the shared material cache.
            let mat = steady ? material(style) : Self.makeMaterial(style)
            item.entity.model?.materials = [mat]
        }
        if let mark = items[markID] {
            let showMark = level > 0
            controlHoverMarkVisible[markID] = showMark
            mark.entity.isEnabled = showMark
            if showMark, case .glyph(let asset) = mark.style.shape {
                var style = mark.style
                let darkInk = NSColor(white: 0.09, alpha: 1)
                style.color = level >= 1 ? darkInk : (color.blended(withFraction: level, of: darkInk) ?? color)
                let mat = steady ? material(style) : Self.makeMaterial(style)
                (mark.entity.findEntity(named: asset.rawValue) as? ModelEntity)?.model?.materials = [mat]
            }
        }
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

    static func indeterminateGeometry(phase: Double, width: CGFloat) -> (start: Double, span: Double) {
        let u = 0.5 - 0.5 * cos(phase)
        let span = width <= 28 ? 0.42 : (0.16 + 0.14 * sin(.pi * u))
        return ((1.0 - span) * u, span)
    }

    func updateProgressTrack(_ id: UUID, width: CGFloat, height: CGFloat, style: RealitySurfaceStyle) {
        guard let item = items[id], let rawProgress = style.progress else { return }
        let target = rawProgress.isFinite ? min(1, max(0, rawProgress)) : 0
        let color = style.progressColor ?? NSColor(DashboardTheme.accent)
        let animated = style.progressAnimated && stage != nil && stage?.suspended != true
        if style.progressIndeterminate {
            if !animated {
                progressTracks.removeValue(forKey: id)
                let span = width <= 28 ? 0.42 : 0.24
                item.entity.renderProgressBar(width: width, height: height,
                                              start: (1.0 - span) / 2, span: span, color: color, active: false)
                retireClockIfIdle()
                return
            }
            let phase = progressTracks[id]?.phase ?? 0
            progressTracks[id] = ProgressMotion(width: width, height: height, displayed: 0, target: 0,
                                                indeterminate: true, phase: phase, color: color)
            let (start, span) = Self.indeterminateGeometry(phase: phase, width: width)
            item.entity.renderProgressBar(width: width, height: height,
                                          start: start, span: span, color: color, active: true)
            startMotionClock()
            return
        }
        let wasIndeterminate = progressTracks[id]?.indeterminate == true
        let current = wasIndeterminate ? 0 : (progressTracks[id]?.displayed ?? progressDisplayed[id] ?? target)
        if !animated || target == 0 || abs(current - target) < 0.0005 {
            progressTracks.removeValue(forKey: id)
            progressDisplayed[id] = target
            item.entity.renderProgressBar(width: width, height: height,
                                          start: 0, span: target, color: color, active: false)
            retireClockIfIdle()
            return
        }
        let phase = progressTracks[id]?.phase ?? 0
        progressTracks[id] = ProgressMotion(width: width, height: height, displayed: current, target: target,
                                            indeterminate: false, phase: phase, color: color)
        progressDisplayed[id] = current
        item.entity.renderProgressBar(width: width, height: height,
                                      start: 0, span: current, color: color, active: true)
        startMotionClock()
    }

    func turn(_ id: UUID, degrees: Float, duration: Double) {
        guard let pivot = items[id]?.entity.findEntity(named: "row-pivot"), duration == 0 || stage?.suspended != true else { return }
        let target = degrees * .pi / 180
        if duration <= 0 {
            rowTurns.removeValue(forKey: id)
            pivot.orientation = simd_quatf(angle: target, axis: [1, 0, 0])
            retireClockIfIdle()
            return
        }
        let current = rowTurns[id]?.angle ?? (2 * atan2(pivot.orientation.imag.x, pivot.orientation.real))
        rowTurns[id] = RowTurnMotion(from: current, to: target, duration: duration)
        startMotionClock()
    }
}
