import AppKit
import SwiftUI
import QuartzCore
import V2rayMKit

struct DashboardTrendPlot: NSViewRepresentable {
    @Environment(\.realityScene) private var scene
    let configuration: TrendFrameConfiguration
    func makeNSView(context: Context) -> TrendLayerView { TrendLayerView() }
    func updateNSView(_ view: TrendLayerView, context: Context) { view.setScene(scene); view.configure(configuration) }
    static func dismantleNSView(_ view: TrendLayerView, coordinator: ()) { view.stop() }
}

@MainActor final class TrendLayerView: DashboardLayerView {
    private let realityAnchor = RealitySurfaceAnchor()
    private let realityPlot = RealityPlotModel()
    private weak var sceneOwner: RealityWindowScene?
    private let clip = CALayer()
    private var gridPath: CGPath?
    private var baselinePath: CGPath?
    private let gridColor = NSColor.white.withAlphaComponent(0.08).cgColor
    private let baselineColor = NSColor.white.withAlphaComponent(0.13).cgColor
    private var heldStrokes: [RealityPlotStroke] = []
    private var heldOpacity: Float = 1
    private var seenResume: Date?
    private var frozenSnapshotDate: Date?
    private var frozenDisplayDate: Date?
    private var frozenCeiling: Double?
    private var frozenSamples: [TrafficTrendSample] = []
    private var frozenMorphField: TrendMorphField?
    private var wasCrossfadingBeforeFreeze = false
    private(set) var renderedDisplayDate: Date?
    private(set) var renderedCeiling: Double?
    private var renderedSamples: [TrafficTrendSample] = []
    private struct GlideBridge {
        let fromDate: Date
        let fromCeiling: Double
        let frozenSamples: [TrafficTrendSample]
        let startedAt: Date
        let duration: TimeInterval
        var cachedLive: [TrafficTrendSample] = []
        var mergedInput: TrendLayerInput?
        mutating func input(for live: [TrafficTrendSample]) -> TrendLayerInput {
            if let mergedInput, cachedLive == live { return mergedInput }
            cachedLive = live
            let combined = TrendLayerInput(TrafficTrendCatchUp.mergedSamples(frozen: frozenSamples, live: live))
            mergedInput = combined
            return combined
        }
    }
    private struct MorphBridge {
        let from: TrendMorphField
        let startedAt: Date
        let duration: TimeInterval
        var lastSnapshot: TrendMorphField
    }
    private var glide: GlideBridge?
    private var morph: MorphBridge?
    private var pendingMorphFrom: TrendMorphField?
    var isGliding: Bool { glide != nil }
    var isMorphing: Bool { morph != nil }
    private(set) var morphProgress = 0.0
    private var awaitingResumeSnapshot: Bool { frozenSnapshotDate != nil }
    private var transitioning = false
    private var blendStart: Date?
    private var settledSample: Date?
    private var settledCeiling: Double?
    private var completedBlendAt: Date?
    private(set) var blendFraction = 1.0
    var hasHeldFrame: Bool { !heldStrokes.isEmpty }
    let clock = DashboardDisplayClock()
    private var configuration: TrendFrameConfiguration?
    private var screenObserver: NSObjectProtocol?
    let current = TrendLayerGroup(), old = TrendLayerGroup()
    private let morphLayer = TrendMorphLayerGroup()
    private var gridSize = CGSize(width: -1, height: -1)
    private(set) var gridBuilds = 0
    override init(frame: NSRect = .zero) {
        super.init(frame: frame)
        clip.masksToBounds = true
        layer?.addSublayer(clip)
        clip.addSublayer(old.root)
        clip.addSublayer(current.root)
        clip.addSublayer(morphLayer.root)
        clock.onFrame = { [weak self] in self?.renderFrame(at: $0) }
        addSubview(realityAnchor)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    func setScene(_ scene: RealityWindowScene?) {
        sceneOwner = scene
        clip.isHidden = scene != nil
        realityAnchor.frame = bounds
        realityAnchor.configure(scene: scene, style: .init(shape: .panel(0), color: NSColor(DashboardTheme.background), depth: 0.1, level: 5, insidePage: true))
        scene?.attachDrawing(realityPlot.entity, to: realityAnchor.surfaceID)
    }
    func configure(_ configuration: TrendFrameConfiguration, at date: Date = Date()) {
        self.configuration = configuration
        guard !frozen else { return }
        present(configuration, at: date)
    }

    private func present(_ configuration: TrendFrameConfiguration, at date: Date) {
        let resume = configuration.catchUp
        let newResume = resume != nil && resume?.startedAt != seenResume
        let refreshedAfterFreeze = frozenSnapshotDate.map { configuration.presentationActive && configuration.now > $0 } ?? false
        if newResume || refreshedAfterFreeze {
            let fromDate = frozenDisplayDate ?? renderedDisplayDate ?? resume?.displayDate
            let fromCeiling = frozenCeiling ?? renderedCeiling ?? resume?.ceiling ?? configuration.maximum
            let fromSamples: [TrafficTrendSample]
            if !frozenSamples.isEmpty { fromSamples = frozenSamples }
            else if !renderedSamples.isEmpty { fromSamples = renderedSamples }
            else { fromSamples = resume?.samples ?? [] }
            let targetDate = configuration.animate && configuration.presentationActive ? date : configuration.now
            let gap = fromDate.map { targetDate.timeIntervalSince($0) } ?? 0
            let canGlide = frozenMorphField == nil && !wasCrossfadingBeforeFreeze && !transitioning
                && !configuration.reduceMotion && configuration.animate
                && !fromSamples.isEmpty && !configuration.input.samples.isEmpty
                && gap > 0 && gap < TrafficTrend.duration
            let morphSource: TrendMorphField? = {
                if let frozenMorphField { return frozenMorphField }
                guard !fromSamples.isEmpty, let fromDate else { return nil }
                return TrendMorphField(samples: fromSamples, displayDate: fromDate, ceiling: fromCeiling)
            }()
            if canGlide, let fromDate {
                heldStrokes = []
                heldOpacity = 1
                morph = nil
                pendingMorphFrom = nil
                morphProgress = 0
                withoutActions { old.clear(); morphLayer.clear() }
                glide = GlideBridge(fromDate: fromDate, fromCeiling: fromCeiling,
                                    frozenSamples: fromSamples, startedAt: date,
                                    duration: TrafficTrendCatchUp.bridgeDuration(for: gap))
                transitioning = false
                blendStart = nil
            } else if !configuration.reduceMotion, configuration.animate, let morphSource {
                glide = nil
                if !configuration.input.samples.isEmpty {
                    heldStrokes = []
                    heldOpacity = 1
                    pendingMorphFrom = nil
                    transitioning = false
                    blendStart = nil
                    morphProgress = 0
                    withoutActions { old.clear(); current.clear() }
                    morph = MorphBridge(from: morphSource, startedAt: date,
                                        duration: TrendMorphField.duration, lastSnapshot: morphSource)
                } else {
                    // Live telemetry is empty after long background: retain the frozen
                    // chart until a real target arrives, then warp-morph into it.
                    morph = nil
                    morphProgress = 0
                    if !awaitingResumeSnapshot { captureVisibleFrame() }
                    if !hasHeldFrame, let resume, !resume.samples.isEmpty {
                        old.update(input: TrendLayerInput(resume.samples), date: resume.displayDate, ceiling: resume.ceiling,
                                   reveal: 1, opacity: 1, size: bounds.size)
                        captureVisibleFrame()
                    }
                    pendingMorphFrom = morphSource
                    transitioning = hasHeldFrame
                    blendStart = nil
                }
            } else {
                glide = nil
                morph = nil
                pendingMorphFrom = nil
                morphProgress = 0
                withoutActions { morphLayer.clear() }
                if !awaitingResumeSnapshot { captureVisibleFrame() }
                if !hasHeldFrame, let resume, !resume.samples.isEmpty {
                    // SwiftUI can recreate the native view during navigation.
                    old.update(input: TrendLayerInput(resume.samples), date: resume.displayDate, ceiling: resume.ceiling,
                               reveal: 1, opacity: 1, size: bounds.size)
                    captureVisibleFrame()
                }
                transitioning = hasHeldFrame
                blendStart = nil
            }
            seenResume = resume?.startedAt
            frozenSnapshotDate = nil
            frozenDisplayDate = nil
            frozenCeiling = nil
            frozenSamples = []
            frozenMorphField = nil
            wasCrossfadingBeforeFreeze = false
        }
        guard !awaitingResumeSnapshot else { return }
        renderFrame(at: date)
        attachClock()
    }

    /// Freeze actual paths, viewport offsets and partially blended opacities.
    /// Repeated hide/show therefore starts at exactly the last drawn composition.
    private func captureVisibleFrame() {
        heldStrokes = plotStrokes().filter { $0.opacity >= 1.0 / 255 }
        heldOpacity = 1
        withoutActions {
            old.clear(); current.clear(); morphLayer.clear()
        }
    }

    private func attachClock() {
        let gliding = glide != nil && configuration?.reduceMotion == false
        let morphing = morph != nil && configuration?.reduceMotion == false
        let blending = transitioning && blendStart != nil && configuration?.reduceMotion == false
        clock.attach(window: window, enabled: !frozen && !awaitingResumeSnapshot &&
                     (gliding || morphing || blending || (!transitioning && configuration?.enabled == true)))
    }

    private func renderFrame(at date: Date) {
        guard !frozen, !awaitingResumeSnapshot, let configuration else { return }
        let frame = configuration.frame(at: date)
        if var active = glide {
            guard !frame.input.samples.isEmpty, configuration.animate, !configuration.reduceMotion else {
                glide = nil
                update(input: frame.input, date: frame.date, ceiling: configuration.maximum, reveal: 1, opacity: 1)
                attachClock()
                return
            }
            let raw = min(1, max(0, date.timeIntervalSince(active.startedAt) / active.duration))
            let eased = raw * raw * (3 - 2 * raw)
            let displayDate = active.fromDate.addingTimeInterval(frame.date.timeIntervalSince(active.fromDate) * eased)
            let displayCeiling = active.fromCeiling + (configuration.maximum - active.fromCeiling) * eased
            let merged = active.input(for: frame.input.samples)
            glide = active
            update(input: merged, date: displayDate, ceiling: displayCeiling, reveal: 1, opacity: 1)
            if raw >= 1 {
                glide = nil
                settledSample = frame.input.samples.last?.date
                settledCeiling = configuration.maximum
                completedBlendAt = date
                attachClock()
            }
        } else if let pending = pendingMorphFrom {
            // Missing telemetry may outlast the five-minute window.
            // Hold the frozen chart until a real target arrives, then start warp-morph.
            guard !frame.input.samples.isEmpty else { updateRealityPlot(); return }
            pendingMorphFrom = nil
            heldStrokes = []
            heldOpacity = 1
            transitioning = false
            blendStart = nil
            if configuration.reduceMotion || !configuration.animate {
                morph = nil
                morphProgress = 1
                withoutActions { morphLayer.clear() }
                update(input: frame.input, date: frame.date, ceiling: configuration.maximum, reveal: 1, opacity: 1)
                attachClock()
            } else {
                morph = MorphBridge(from: pending, startedAt: date, duration: TrendMorphField.duration, lastSnapshot: pending)
                renderMorphFrame(at: date, frame: frame, configuration: configuration)
                attachClock()
            }
        } else if morph != nil {
            renderMorphFrame(at: date, frame: frame, configuration: configuration)
        } else if transitioning {
            // Missing telemetry may outlast the entire five-minute window.
            // Keep the saved composition until a real target is available.
            guard !frame.input.samples.isEmpty else { updateRealityPlot(); return }
            let start = blendStart ?? date
            blendStart = start
            blendFraction = configuration.reduceMotion ? 1 : TrafficTrendCatchUp.progress(after: date.timeIntervalSince(start))
            heldOpacity = Float(1 - blendFraction)
            update(input: frame.input, date: frame.date, ceiling: configuration.maximum,
                   reveal: 1, opacity: blendFraction)
            if blendFraction >= 1 {
                heldStrokes = []
                heldOpacity = 1
                settledSample = frame.input.samples.last?.date
                settledCeiling = configuration.maximum
                completedBlendAt = date
                transitioning = false
                blendStart = nil
                attachClock()
            }
        } else {
            if settledCeiling != configuration.maximum { settledCeiling = nil }
            let retirement = frame.retirement.flatMap { $0.startedAt > (completedBlendAt ?? .distantPast) ? $0 : nil }
            update(input: frame.input, date: frame.date, ceiling: settledCeiling ?? frame.ceiling,
                   reveal: settledSample != nil && settledSample == frame.input.samples.last?.date ? 1 : frame.reveal,
                   opacity: retirement == nil ? 1 : frame.opacity, retired: frame.retired, retirement: retirement)
        }
    }

    private func renderMorphFrame(at date: Date, frame: TrendFrameConfiguration.Frame, configuration: TrendFrameConfiguration) {
        guard var active = morph else { return }
        guard !frame.input.samples.isEmpty, configuration.animate, !configuration.reduceMotion else {
            morph = nil
            morphProgress = 1
            withoutActions { morphLayer.clear() }
            update(input: frame.input, date: frame.date, ceiling: configuration.maximum, reveal: 1, opacity: 1)
            attachClock()
            return
        }
        let raw = min(1, max(0, date.timeIntervalSince(active.startedAt) / active.duration))
        morphProgress = raw
        let targetField = TrendMorphField(samples: frame.input.samples, displayDate: frame.date, ceiling: configuration.maximum)
        let (paths, snapshot) = active.from.morphed(to: targetField, progress: raw, size: bounds.size)
        active.lastSnapshot = snapshot
        morph = active
        renderedDisplayDate = frame.date
        renderedCeiling = configuration.maximum
        renderedSamples = frame.input.samples
        if raw >= 1 {
            morph = nil
            morphProgress = 1
            settledSample = frame.input.samples.last?.date
            settledCeiling = configuration.maximum
            completedBlendAt = date
            withoutActions { morphLayer.clear() }
            update(input: frame.input, date: frame.date, ceiling: configuration.maximum, reveal: 1, opacity: 1)
            attachClock()
        } else {
            withoutActions {
                old.clear()
                current.clear()
                morphLayer.update(paths: paths)
            }
            updateRealityPlot()
        }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        if let window {
            screenObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification,
                object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.attachClock() }
                }
        }
        attachClock()
    }
    override func freeze() {
        clock.freeze()
        if !frozen, configuration != nil {
            if let active = morph {
                frozenMorphField = active.lastSnapshot
                morph = nil
            } else if let pending = pendingMorphFrom {
                frozenMorphField = pending
                pendingMorphFrom = nil
            } else {
                frozenMorphField = nil
            }
            wasCrossfadingBeforeFreeze = transitioning && hasHeldFrame && frozenMorphField == nil
            frozenDisplayDate = renderedDisplayDate ?? configuration?.now
            frozenCeiling = renderedCeiling ?? configuration?.maximum
            frozenSamples = renderedSamples.isEmpty ? (configuration?.input.samples ?? []) : renderedSamples
            glide = nil
            captureVisibleFrame()
            frozenSnapshotDate = configuration?.now
        }
        super.freeze()
    }
    override func thaw() {
        guard frozen else { return }
        super.thaw()
        clock.thaw()
        if let configuration { present(configuration, at: Date()) }
    }
    func stop() {
        freeze()
        realityAnchor.detach()
    }
    isolated deinit {
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        realityAnchor.detach()
    }
    override func layout() {
        super.layout()
        withoutActions {
            if !clip.isHidden { clip.frame = bounds }
            if gridSize != bounds.size {
                gridSize = bounds.size; gridBuilds += 1
                let lines = CGMutablePath(), bottom = CGMutablePath()
                for index in 0...6 {
                    let path = index == 6 ? bottom : lines
                    let y = 3 + Double(index) / 6 * max(0, bounds.height - 6)
                    path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: bounds.width, y: y))
                }
                gridPath = lines; baselinePath = bottom
            }
            current.resize(bounds.size); old.resize(bounds.size)
        }
        realityAnchor.frame = bounds
        realityAnchor.configure(scene: sceneOwner, style: .init(shape: .panel(0), color: NSColor(DashboardTheme.background), depth: 0.1, level: 5, insidePage: true))
        updateRealityPlot()
    }
    func update(input: TrendLayerInput, date: Date, ceiling: Double, reveal: Double, opacity: Double,
                retired: TrendLayerInput? = nil, retirement: TrafficTrendRetirement? = nil) {
        guard !frozen else { return }
        renderedDisplayDate = date
        renderedCeiling = ceiling
        renderedSamples = input.samples
        withoutActions {
            current.update(input: input, date: date, ceiling: ceiling, reveal: reveal, opacity: opacity, size: bounds.size)
            if let retired, let retirement, opacity < 1 {
                old.update(input: retired, date: retirement.displayDate, ceiling: retirement.ceiling,
                           reveal: 1, opacity: 1 - opacity, size: bounds.size)
            } else { old.clear() }
        }
        updateRealityPlot()
    }
    private func updateRealityPlot() {
        guard sceneOwner != nil else { return }
        var strokes: [RealityPlotStroke] = []
        if let gridPath { strokes.append(.init(path: gridPath, color: gridColor, width: 0.5, zOrder: 0)) }
        if let baselinePath { strokes.append(.init(path: baselinePath, color: baselineColor, width: 0.5, zOrder: 0)) }
        strokes += plotStrokes()
        realityPlot.update(strokes, size: bounds.size)
        sceneOwner?.attachDrawing(realityPlot.entity, to: realityAnchor.surfaceID)
    }
    func plotStrokes() -> [RealityPlotStroke] {
        var strokes: [RealityPlotStroke] = []
        if heldOpacity > 0 {
            for var stroke in heldStrokes {
                stroke.opacity *= heldOpacity
                if stroke.opacity >= 1.0 / 255 { strokes.append(stroke) }
            }
        }
        var nextZ = 1
        for group in [old.root, current.root, morphLayer.root] where !group.isHidden && group.opacity > 0 {
            for case let shape as CAShapeLayer in group.sublayers ?? [] {
                if let path = shape.path, !path.isEmpty, let color = shape.strokeColor ?? shape.fillColor {
                    strokes.append(.init(path: path, color: color, width: shape.strokeColor == nil ? 1.2 : shape.lineWidth,
                                         offset: group.position.x + shape.position.x, opacity: group.opacity * shape.opacity,
                                         zOrder: nextZ))
                    nextZ += 1
                }
            }
        }
        return strokes
    }
}
