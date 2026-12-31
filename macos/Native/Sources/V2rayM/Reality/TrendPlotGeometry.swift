import AppKit
import QuartzCore
import V2rayMKit

final class TrendLayerInput {
    let samples: [TrafficTrendSample]
    init(_ samples: [TrafficTrendSample]) { self.samples = samples }
}

/// Data-space curves are independent of the clock, viewport and vertical scale.
struct TrendLayerGeometry {
    struct Series {
        let history: CGPath
        let dots: [CGPoint]
        let tail: (CGPoint, CGPoint)?
    }
    let origin: Date
    let series: [Series]
    init(_ samples: [TrafficTrendSample]) {
        origin = samples.first?.date ?? .distantPast
        let origin = self.origin
        series = [\TrafficTrendSample.upload, \.download, \.directUpload, \.directDownload].map { key in
            let history = CGMutablePath()
            var dots: [CGPoint] = [], tail: (CGPoint, CGPoint)?
            var previous: TrafficTrendSample?
            var lastPosition = CGPoint.zero
            for (index, point) in samples.enumerated() {
                let position = CGPoint(x: point.date.timeIntervalSince(origin), y: point[keyPath: key])
                if let previous, previous.segment == point.segment, point.date.timeIntervalSince(previous.date) < 12 {
                    if index == samples.count - 1 { tail = (lastPosition, position) }
                    else { Self.curve(history, from: lastPosition, to: position) }
                } else { history.move(to: position); dots.append(position) }
                previous = point; lastPosition = position
            }
            return Series(history: history, dots: dots, tail: tail)
        }
    }
    static func curve(_ path: CGMutablePath, from: CGPoint, to: CGPoint) {
        let middle = (from.x + to.x) / 2
        path.addCurve(to: to, control1: CGPoint(x: middle, y: from.y), control2: CGPoint(x: middle, y: to.y))
    }
}

/// Immutable animation inputs change with telemetry, not with display ticks.
struct TrendFrameConfiguration {
    let input: TrendLayerInput
    let retired: TrendLayerInput?
    let now: Date
    let maximum: Double
    let animate: Bool
    let presentationActive: Bool
    let reduceMotion: Bool
    let catchUp: TrafficTrendCatchUp?
    let retirement: TrafficTrendRetirement?
    let scaleFrom: Double
    let scaleTo: Double
    let scaleChanged: Date
    let sampleArrived: Date
    var enabled: Bool {
        presentationActive && animate && (!input.samples.isEmpty || retirement != nil)
    }
    struct Frame {
        let input: TrendLayerInput
        let date: Date
        let ceiling: Double
        let reveal: Double
        let opacity: Double
        let retired: TrendLayerInput?
        let retirement: TrafficTrendRetirement?
    }
    func frame(at wallDate: Date) -> Frame {
        let date = animate && presentationActive ? wallDate : now
        func eased(_ elapsed: Double) -> Double {
            let t = min(1, max(0, elapsed / 1.2))
            return t * t * (3 - 2 * t)
        }
        let ceiling = animate ? scaleFrom + (scaleTo - scaleFrom) * eased(date.timeIntervalSince(scaleChanged)) : maximum
        return Frame(input: input, date: date, ceiling: ceiling,
            reveal: animate ? eased(date.timeIntervalSince(sampleArrived)) : 1,
            opacity: animate ? (retirement?.progress(at: wallDate) ?? 1) : 1,
            retired: animate ? retired : nil, retirement: animate ? retirement : nil)
    }
}

@MainActor final class TrendLayerGroup {
    let root = CALayer()
    private let lines = (0..<4).map { _ in CAShapeLayer() }
    private let tails = (0..<4).map { _ in CAShapeLayer() }
    private let dots = (0..<4).map { _ in CAShapeLayer() }
    private var input: TrendLayerInput?
    private var geometry: TrendLayerGeometry?
    private var selectedSamples: [TrafficTrendSample] = []
    private var size = CGSize.zero
    private var ceiling = Double.nan
    private var reveal = Double.nan
    private var date = Date.distantPast
    private(set) var geometryBuilds = 0
    private(set) var projections = 0
    private(set) var tailBuilds = 0
    init() {
        let colors = [DashboardTheme.proxyUpload, DashboardTheme.proxyDownload, DashboardTheme.directUpload, DashboardTheme.directDownload]
        for index in 0..<4 {
            for shape in [lines[index], tails[index], dots[index]] {
                shape.contentsScale = 2
                shape.fillColor = shape === dots[index] ? NSColor(colors[index]).cgColor : nil
                shape.strokeColor = shape === dots[index] ? nil : NSColor(colors[index]).cgColor
                shape.lineWidth = 1.5; shape.lineCap = .round; shape.lineJoin = .round
                root.addSublayer(shape)
            }
        }
    }
    func clear() {
        guard input != nil else { return }
        input = nil; geometry = nil; selectedSamples = []; root.isHidden = true
        for shape in lines + tails + dots { shape.path = nil }
    }
    func resize(_ size: CGSize) {
        guard size != self.size, let input else { return }
        update(input: input, date: date, ceiling: ceiling, reveal: reveal, opacity: Double(root.opacity), size: size)
    }
    func update(input: TrendLayerInput, date: Date, ceiling: Double, reveal: Double, opacity: Double, size: CGSize) {
        var changed = false
        if self.input !== input {
            let selected = input.samples
            if geometry == nil || selectedSamples != selected {
                selectedSamples = selected
                geometry = TrendLayerGeometry(selected); geometryBuilds += 1; changed = true
            }
            self.input = input
        }
        guard let geometry else { return }
        root.isHidden = false
        if root.opacity != Float(opacity) { root.opacity = Float(opacity) }
        let ceiling = max(1, ceiling)
        let project = changed || size != self.size || ceiling != self.ceiling
        var transform = CGAffineTransform(a: max(0, size.width - 4) / TrafficTrend.duration, b: 0, c: 0,
                                         d: -max(0, size.height - 6) / ceiling, tx: 2, ty: size.height - 3)
        if project {
            projections += 1
            for (index, series) in geometry.series.enumerated() {
                lines[index].path = series.history.copy(using: &transform)
                let path = CGMutablePath()
                for point in series.dots {
                    let p = point.applying(transform)
                    path.addEllipse(in: CGRect(x: p.x - 1.2, y: p.y - 1.2, width: 2.4, height: 2.4))
                }
                dots[index].path = path
            }
        }
        if project || reveal != self.reveal {
            tailBuilds += 1
            for (index, series) in geometry.series.enumerated() {
                guard let (from, end) = series.tail else { tails[index].path = nil; continue }
                let to = CGPoint(x: from.x + (end.x - from.x) * reveal, y: from.y + (end.y - from.y) * reveal)
                let path = CGMutablePath(); path.move(to: from.applying(transform))
                TrendLayerGeometry.curve(path, from: from.applying(transform), to: to.applying(transform))
                tails[index].path = path
            }
        }
        let offset = selectedSamples.isEmpty ? 0 : (1 - date.timeIntervalSince(geometry.origin) / TrafficTrend.duration) * max(0, size.width - 4)
        if root.position.x != offset { root.position = CGPoint(x: offset, y: 0) }
        self.date = date; self.size = size; self.ceiling = ceiling; self.reveal = reveal
    }
}

/// Samples normalized traffic curves across the 5-minute viewport and generates
/// edge-anchored wave-warped curves for seamless long-background recovery.
struct TrendMorphField: Equatable {
    static let gridCount = 96
    static let duration: TimeInterval = 1.05
    let us: [[Double]]
    let values: [[Double]]
    let hasSignal: [Bool]
    let minU: Double
    let maxU: Double

    static let uniformU: [Double] = (0..<gridCount).map { Double($0) / Double(gridCount - 1) }

    init(values: [[Double]], us: [[Double]]? = nil, minU: Double = 0, maxU: Double = 1) {
        self.values = values
        self.us = us ?? Array(repeating: Self.uniformU, count: values.count)
        self.hasSignal = values.map { series in series.contains { $0 > 0.002 } }
        self.minU = min(1, max(0, minU))
        self.maxU = min(1, max(self.minU, maxU))
    }

    init(samples: [TrafficTrendSample], displayDate: Date, ceiling: Double) {
        let count = Self.gridCount
        let scale = max(1, ceiling)
        let windowStart = displayDate.addingTimeInterval(-TrafficTrend.duration)
        let keys: [KeyPath<TrafficTrendSample, Double>] = [
            \.upload, \.download, \.directUpload, \.directDownload
        ]
        guard !samples.isEmpty else {
            self.init(values: Array(repeating: Array(repeating: 0, count: count), count: 4), minU: 0, maxU: 0)
            return
        }
        let firstU = min(1, max(0, samples.first!.date.timeIntervalSince(windowStart) / TrafficTrend.duration))
        let lastU = min(1, max(firstU, samples.last!.date.timeIntervalSince(windowStart) / TrafficTrend.duration))
        var result = Array(repeating: Array(repeating: 0.0, count: count), count: 4)
        var cursor = 0
        for i in 0..<count {
            let u = Double(i) / Double(count - 1)
            let t = windowStart.addingTimeInterval(u * TrafficTrend.duration)
            while cursor + 1 < samples.count && samples[cursor + 1].date <= t {
                cursor += 1
            }
            let current = samples[cursor]
            if cursor + 1 < samples.count {
                let next = samples[cursor + 1]
                if t >= current.date && t <= next.date {
                    let span = next.date.timeIntervalSince(current.date)
                    if current.segment == next.segment, span > 0, span < 12 {
                        let frac = t.timeIntervalSince(current.date) / span
                        let smooth = frac * frac * (3 - 2 * frac)
                        for s in 0..<4 {
                            let y0 = current[keyPath: keys[s]]
                            let y1 = next[keyPath: keys[s]]
                            result[s][i] = min(1, max(0, (y0 + (y1 - y0) * smooth) / scale))
                        }
                        continue
                    }
                }
            }
            var nearest: TrafficTrendSample?
            if abs(t.timeIntervalSince(current.date)) <= 2.5 { nearest = current }
            else if cursor + 1 < samples.count, abs(t.timeIntervalSince(samples[cursor + 1].date)) <= 2.5 {
                nearest = samples[cursor + 1]
            }
            if let nearest {
                for s in 0..<4 {
                    result[s][i] = min(1, max(0, nearest[keyPath: keys[s]] / scale))
                }
            }
        }
        self.init(values: result, minU: firstU, maxU: lastU)
    }

    func morphed(to target: TrendMorphField, progress rawP: Double, size: CGSize) -> (paths: [CGPath], snapshot: TrendMorphField) {
        let p = min(1, max(0, rawP))
        let globalEased = p * p * (3 - 2 * p)
        let count = Self.gridCount
        let plotW = max(0, size.width - 4)
        let plotH = max(0, size.height - 6)
        let waveLag = 0.28
        let seriesStagger = 0.035
        let localSpan = 1.0 - waveLag - 3 * seriesStagger
        let startU = minU + (target.minU - minU) * globalEased
        let endU = maxU + (target.maxU - maxU) * globalEased
        let startIdx = max(0, Int(floor(startU * Double(count - 1))))
        let endIdx = min(count - 1, Int(ceil(endU * Double(count - 1))))
        var paths: [CGPath] = []
        paths.reserveCapacity(4)
        var snapshotUs = Array(repeating: Self.uniformU, count: 4)
        var snapshotValues = Array(repeating: Array(repeating: 0.0, count: count), count: 4)

        for s in 0..<4 {
            let fromUSeries = us[s]
            let toUSeries = target.us[s]
            let fromSeries = values[s]
            let toSeries = target.values[s]
            let activeSeries = hasSignal[s] || target.hasSignal[s]
            let path = CGMutablePath()
            var moved = false
            for i in 0..<count {
                let u = Self.uniformU[i]
                let local: Double
                if p <= 0 { local = 0 }
                else if p >= 1 { local = 1 }
                else {
                    let lag = (1 - u) * waveLag + Double(s) * seriesStagger
                    local = min(1, max(0, (p - lag) / localSpan))
                }
                let eased = local <= 0 ? 0 : (local >= 1 ? 1 : local * local * (3 - 2 * local))
                let env = (local <= 0 || local >= 1) ? 0 : sin(.pi * local)
                let fromU = fromUSeries[i]
                let toU = toUSeries[i]
                let fromY = fromSeries[i]
                let toY = toSeries[i]
                let delta = abs(toY - fromY)
                let baseU = local <= 0 ? fromU : (local >= 1 ? toU : fromU + (toU - fromU) * eased)
                let baseY = local <= 0 ? fromY : (local >= 1 ? toY : fromY + (toY - fromY) * eased)
                let yWarp: Double
                let xWarp: Double
                if activeSeries && env > 1e-6 {
                    let energy = max(fromY, toY)
                    let ampY = (energy > 0.004 || delta > 0.004)
                        ? (0.022 + 0.045 * energy + 0.16 * delta)
                        : 0.0
                    yWarp = env * sin(u * .pi * 4.5 - p * .pi * 3.0 + Double(s) * 0.9) * ampY
                    let edge = sin(.pi * u)
                    xWarp = env * edge * sin(u * .pi * 3.0 + p * .pi * 2.4 + Double(s) * 0.7) * 0.022
                } else {
                    yWarp = 0
                    xWarp = 0
                }
                let finalY = env == 0 ? baseY : min(1, max(0, baseY + yWarp))
                let finalU = env == 0 ? baseU : min(1, max(0, baseU + xWarp))
                snapshotUs[s][i] = finalU
                snapshotValues[s][i] = finalY
                guard i >= startIdx && i <= endIdx else { continue }
                let pt = CGPoint(x: 2 + finalU * plotW, y: (size.height - 3) - finalY * plotH)
                if !moved { path.move(to: pt); moved = true }
                else { path.addLine(to: pt) }
            }
            paths.append(path)
        }
        return (paths, TrendMorphField(values: snapshotValues, us: snapshotUs, minU: startU, maxU: endU))
    }
}

@MainActor final class TrendMorphLayerGroup {
    let root = CALayer()
    private let lines = (0..<4).map { _ in CAShapeLayer() }
    init() {
        let colors = [DashboardTheme.proxyUpload, DashboardTheme.proxyDownload, DashboardTheme.directUpload, DashboardTheme.directDownload]
        root.isHidden = true
        for index in 0..<4 {
            let shape = lines[index]
            shape.contentsScale = 2
            shape.fillColor = nil
            shape.strokeColor = NSColor(colors[index]).cgColor
            shape.lineWidth = 1.5; shape.lineCap = .round; shape.lineJoin = .round
            root.addSublayer(shape)
        }
    }
    func update(paths: [CGPath]) {
        root.isHidden = false
        root.opacity = 1
        for index in 0..<min(4, paths.count) {
            lines[index].path = paths[index]
        }
    }
    func clear() {
        guard !root.isHidden else { return }
        root.isHidden = true
        for shape in lines { shape.path = nil }
    }
}
