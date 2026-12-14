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
