import Combine
import AppKit
import SwiftUI
import RealityKit

extension RealityWindowScene {
    func observeScroll(_ clip: NSClipView, for anchor: RealitySurfaceAnchor) {
        let id = ObjectIdentifier(clip)
        if let existing = scrolling[id] {
            existing.anchors.add(anchor)
            return
        }
        let observation = ScrollObservation()
        scrolling[id] = observation
        observation.anchors.add(anchor)
        clip.postsBoundsChangedNotifications = true
        observation.token = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
            object: clip, queue: .main) { [weak self, weak observation] _ in
                MainActor.assumeIsolated {
                    self?.stage?.nativeScrollDidChange()
                    for anchor in observation?.anchors.allObjects ?? [] { anchor.synchronizeGeometry() }
                }
            }
    }
    func stopObservingScroll(for anchor: RealitySurfaceAnchor, clips: [ObjectIdentifier]) {
        for id in clips {
            guard let observation = scrolling[id] else { continue }
            observation.anchors.remove(anchor)
            if observation.anchors.allObjects.isEmpty { scrolling.removeValue(forKey: id) }
        }
    }

    func synchronizeAnchors(recheckScrollAncestors: Bool = false) {
        for (id, anchor) in anchors {
            guard let view = anchor.view else { remove(id); continue }
            if recheckScrollAncestors { view.synchronize() }
            else { view.synchronizeGeometry() }
        }
    }
    func requestLayoutSync(recheckScrollAncestors: Bool = true) {
        needsScrollAncestorCheck = needsScrollAncestorCheck || recheckScrollAncestors
        guard !layoutSyncQueued else { return }
        layoutSyncQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let checkAncestors = self.needsScrollAncestorCheck
            self.needsScrollAncestorCheck = false
            self.layoutSyncQueued = false
            self.stage?.window?.contentView?.layoutSubtreeIfNeeded()
            self.synchronizeAnchors(recheckScrollAncestors: checkAncestors)
            self.stage?.prepareFirstFrame()
        }
    }
    func resize(_ newSize: CGSize) {
        guard newSize.width > 0, newSize.height > 0, newSize != size else { return }
        size = newSize
        var lens = OrthographicCameraComponent()
        // Orthographic scale is the half-height of the visible frustum.
        lens.scale = Float(size.height) / 2000
        lens.scaleDirection = .vertical
        lens.near = 0.01; lens.far = 10
        camera.components.set(lens)
        // Retained native frames are in points. A new camera origin must reposition
        // them even when AppKit sends no new frame during window restoration.
        for id in items.keys { place(id) }
    }
    static func position(_ frame: CGRect, viewport: CGSize, level: Float) -> SIMD3<Float> {
        [Float(frame.midX - viewport.width / 2) / 1000,
         Float(viewport.height / 2 - frame.midY) / 1000, level / 1000]
    }
}
