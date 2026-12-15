import AppKit
import SwiftUI
import QuartzCore
import V2rayMKit

struct DashboardTrendPlot: NSViewRepresentable {
    @Environment(\.realityScene) private var scene
    let configuration: TrendFrameConfiguration
    func makeNSView(context: Context) -> TrendLayerView { TrendLayerView() }
    func updateNSView(_ view: TrendLayerView, context: Context) { view.setScene(scene); view.configure(configuration) }
    static func dismantleNSView(_ view: TrendLayerView, coordinator: ()) { view.freeze() }
}

@MainActor final class TrendLayerView: DashboardLayerView {
    private let realityAnchor = RealitySurfaceAnchor()
    private let realityPlot = RealityPlotModel()
    private weak var sceneOwner: RealityWindowScene?
    private let grid = CAShapeLayer(), baseline = CAShapeLayer(), clip = CALayer()
    private let held = CALayer()
    private var seenResume: Date?
    private var frozenSnapshotDate: Date?
    private var frozenDisplayDate: Date?
    private var frozenCeiling: Double?
    private var frozenSamples: [TrafficTrendSample] = []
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
    private var glide: GlideBridge?
    var isGliding: Bool { glide != nil }
    private var awaitingResumeSnapshot: Bool { frozenSnapshotDate != nil }
    private var transitioning = false
    private var blendStart: Date?
    private var settledSample: Date?
    private var settledCeiling: Double?
    private var completedBlendAt: Date?
    private(set) var blendFraction = 1.0
    var hasHeldFrame: Bool { !(held.sublayers ?? []).isEmpty }
    let clock = DashboardDisplayClock()
    private var configuration: TrendFrameConfiguration?
    private var screenObserver: NSObjectProtocol?
    let current = TrendLayerGroup(), old = TrendLayerGroup()
    private var gridSize = CGSize(width: -1, height: -1)
    private(set) var gridBuilds = 0
    override init(frame: NSRect = .zero) {
        super.init(frame: frame)
        for (shape, alpha) in [(grid, 0.08), (baseline, 0.13)] {
            shape.fillColor = nil; shape.strokeColor = NSColor.white.withAlphaComponent(alpha).cgColor
            shape.lineWidth = 0.5; shape.contentsScale = 2; layer?.addSublayer(shape)
        }
        clip.masksToBounds = true; layer?.addSublayer(clip)
        clip.addSublayer(held); clip.addSublayer(old.root); clip.addSublayer(current.root)
        clock.onFrame = { [weak self] in self?.renderFrame(at: $0) }
        addSubview(realityAnchor)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
    func setScene(_ scene: RealityWindowScene?) {
        sceneOwner = scene
        grid.isHidden = scene != nil; baseline.isHidden = scene != nil; clip.isHidden = scene != nil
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
            let canGlide = !wasCrossfadingBeforeFreeze && !transitioning
                && !configuration.reduceMotion && configuration.animate
                && !fromSamples.isEmpty && !configuration.input.samples.isEmpty
                && gap > 0 && gap < TrafficTrend.duration
            if canGlide, let fromDate {
                withoutActions { held.sublayers = nil; old.clear() }
                glide = GlideBridge(fromDate: fromDate, fromCeiling: fromCeiling,
                                    frozenSamples: fromSamples, startedAt: date,
                                    duration: TrafficTrendCatchUp.bridgeDuration(for: gap))
                transitioning = false
                blendStart = nil
            } else {
                glide = nil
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
            wasCrossfadingBeforeFreeze = false
        }
        guard !awaitingResumeSnapshot else { return }
        renderFrame(at: date)
        attachClock()
    }

    /// Freeze actual paths, viewport offsets and partially blended opacities.
    /// Repeated hide/show therefore starts at exactly the last drawn composition.
    private func captureVisibleFrame() {
        let copies: [CAShapeLayer] = [held, old.root, current.root].flatMap { group -> [CAShapeLayer] in
            guard !group.isHidden, group.opacity > 0 else { return [] }
            return (group.sublayers ?? []).compactMap { layer in
                guard let shape = layer as? CAShapeLayer, let path = shape.path, !path.isEmpty else { return nil }
                let opacity = group.opacity * shape.opacity
                guard opacity >= 1.0 / 255 else { return nil }
                let copy = CAShapeLayer()
                copy.path = path
                copy.strokeColor = shape.strokeColor
                copy.fillColor = shape.fillColor
                copy.lineWidth = shape.lineWidth
                copy.lineCap = shape.lineCap
                copy.lineJoin = shape.lineJoin
                copy.contentsScale = shape.contentsScale
                copy.position = CGPoint(x: group.position.x + shape.position.x, y: 0)
                copy.opacity = opacity
                return copy
            }
        }
        withoutActions {
            held.sublayers = copies
            held.opacity = 1
            old.clear(); current.clear()
        }
    }

    private func attachClock() {
        let gliding = glide != nil && configuration?.reduceMotion == false
        let blending = transitioning && blendStart != nil && configuration?.reduceMotion == false
        clock.attach(window: window, enabled: !frozen && !awaitingResumeSnapshot &&
                     (gliding || blending || (!transitioning && configuration?.enabled == true)))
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
        } else if transitioning {
            // Missing telemetry may outlast the entire five-minute window.
            // Keep the saved composition until a real target is available.
            guard !frame.input.samples.isEmpty else { updateRealityPlot(); return }
            let start = blendStart ?? date
            blendStart = start
            blendFraction = configuration.reduceMotion ? 1 : TrafficTrendCatchUp.progress(after: date.timeIntervalSince(start))
            withoutActions { held.opacity = Float(1 - blendFraction) }
            update(input: frame.input, date: frame.date, ceiling: configuration.maximum,
                   reveal: 1, opacity: blendFraction)
            if blendFraction >= 1 {
                withoutActions { held.sublayers = nil }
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
            wasCrossfadingBeforeFreeze = transitioning && hasHeldFrame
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
    isolated deinit { if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) } }
    override func layout() {
        super.layout()
        withoutActions {
            clip.frame = bounds
            if gridSize != bounds.size {
                gridSize = bounds.size; gridBuilds += 1
                let lines = CGMutablePath(), bottom = CGMutablePath()
                for index in 0...6 {
                    let path = index == 6 ? bottom : lines
                    let y = 3 + Double(index) / 6 * max(0, bounds.height - 6)
                    path.move(to: CGPoint(x: 0, y: y)); path.addLine(to: CGPoint(x: bounds.width, y: y))
                }
                grid.path = lines; baseline.path = bottom
            }
            current.resize(bounds.size); old.resize(bounds.size)
        }
        setScene(sceneOwner)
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
        for shape in [grid, baseline] {
            if let path = shape.path, let color = shape.strokeColor { strokes.append(.init(path: path, color: color, width: shape.lineWidth)) }
        }
        strokes += plotStrokes()
        realityPlot.update(strokes, size: bounds.size)
        sceneOwner?.attachDrawing(realityPlot.entity, to: realityAnchor.surfaceID)
    }
    func plotStrokes() -> [RealityPlotStroke] {
        var strokes: [RealityPlotStroke] = []
        for group in [held, old.root, current.root] where !group.isHidden && group.opacity > 0 {
            for case let shape as CAShapeLayer in group.sublayers ?? [] {
                if let path = shape.path, !path.isEmpty, let color = shape.strokeColor ?? shape.fillColor {
                    strokes.append(.init(path: path, color: color, width: shape.strokeColor == nil ? 1.2 : shape.lineWidth,
                                         offset: group.position.x + shape.position.x, opacity: group.opacity * shape.opacity))
                }
            }
        }
        return strokes
    }
}
