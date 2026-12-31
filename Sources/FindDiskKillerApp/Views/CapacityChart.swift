import FindDiskKillerCore
import SwiftUI

enum CapacityMetric: CaseIterable, Sendable {
    case utilization, used, free

    var glyph: InstrumentGlyph {
        switch self {
        case .utilization: .meter
        case .used: .layers
        case .free: .tray
        }
    }

    var title: String {
        switch self {
        case .utilization: L10n.text("空间利用率")
        case .used: L10n.text("已用")
        case .free: L10n.text("可用空间")
        }
    }

    func value(total: Int64, available: Int64) -> Double {
        switch self {
        case .utilization: Double(total - available) / Double(total)
        case .used: Double(total - available)
        case .free: Double(available)
        }
    }
}

/// Immutable normalized geometry, prepared once per report outside the main actor.
struct CapacityPlot: Sendable {
    let report: CapacityReport
    let start: Date
    let duration: Double
    let scales: [CapacityMetric: Scale]

    struct Scale: Sendable {
        let low: Double
        let extent: Double
        let intervals: Int
        let digits: Int
        let stroke: Path
        let fill: Path
        let isolated: [CGPoint]

        init(rows: [CapacityBucket], metric: CapacityMetric, start: Double, duration: Double) {
            var bottom = Double.infinity, top = -Double.infinity
            for row in rows {
                let a = metric.value(total: row.total, available: row.minimum)
                let b = metric.value(total: row.total, available: row.maximum)
                bottom = min(bottom, a, b)
                top = max(top, a, b)
            }
            // Round in percentage points or decimal GB, including hourly extrema.
            // Keep at least a 1 percentage point / 1 GB window for flat data.
            let unit = metric == .utilization ? 0.01 : 1e9
            let ceiling = metric == .utilization ? 100.0 : Double.infinity
            let padding = (top - bottom) * 0.05
            let lower = max(0, (bottom - padding) / unit)
            let upper = min(ceiling, (top + padding) / unit)
            let target = max(0.25, (upper - lower) / 5)
            let magnitude = pow(10.0, floor(log10(target)))
            let step = [1, 2, 2.5, 5, 10].map { $0 * magnitude }.first { $0 >= target } ?? 10 * magnitude
            let count = max(4, Int(ceil(upper / step) - floor(lower / step)))
            let height = min(ceiling, Double(count) * step)
            let centered = ((lower + upper - height) / (2 * step)).rounded() * step
            let base = min(ceiling - height, max(0, centered)) * unit
            let spread = height * unit
            low = base
            extent = spread
            intervals = count
            digits = step == step.rounded() ? 0 : step * 10 == (step * 10).rounded() ? 1 : 2
            var line = Path(), area = Path(), dots: [CGPoint] = []
            func point(_ row: CapacityBucket, _ time: Int64, _ available: Int64) -> CGPoint {
                let value = metric.value(total: row.total, available: available)
                return CGPoint(x: (Double(time) - start) / duration, y: 1 - (value - base) / spread)
            }
            var origin: CGPoint = .zero
            for (index, row) in rows.enumerated() {
                let a = point(row, row.first, row.firstFree), b = point(row, row.last, row.lastFree)
                if index == 0 || !row.follows(rows[index - 1]) {
                    origin = a
                    line.move(to: a)
                    area.move(to: CGPoint(x: a.x, y: 1))
                } else { line.addLine(to: a) }
                area.addLine(to: a)
                if row.first != row.last {
                    line.addLine(to: b)
                    area.addLine(to: b)
                    // Whiskers show the observed range within an hour, not an invented time of day.
                    let middle = row.first + (row.last - row.first) / 2
                    line.move(to: point(row, middle, row.minimum))
                    line.addLine(to: point(row, middle, row.maximum))
                    line.move(to: b)
                }
                if index + 1 == rows.count || !rows[index + 1].follows(row) {
                    area.addLine(to: CGPoint(x: b.x, y: 1))
                    area.closeSubpath()
                    if origin.x == b.x { dots.append(b) }
                }
            }
            stroke = line
            fill = area
            isolated = dots
        }
    }

    init(report: CapacityReport) async throws {
        self.report = report
        let start = report.range.start(endingAt: report.now)
        self.start = start
        let duration = max(1, report.now.timeIntervalSince(start))
        self.duration = duration
        var scales: [CapacityMetric: Scale] = [:]
        if !report.rows.isEmpty {
            for metric in CapacityMetric.allCases {
                try Task.checkCancellation()
                scales[metric] = Scale(rows: report.rows, metric: metric, start: start.timeIntervalSince1970, duration: duration)
            }
        }
        self.scales = scales
    }

    func x(_ date: Date) -> CGFloat { date.timeIntervalSince(start) / duration }

    /// Pointer inspection in a gap should never pull up an unrelated sample.
    func nearest(_ fraction: CGFloat, tolerance: CGFloat) -> Int? {
        let target = start.timeIntervalSince1970 + fraction * duration
        let rows = report.rows
        var lower = 0, upper = rows.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if Double(rows[mid].last) < target { lower = mid + 1 } else { upper = mid }
        }
        var best: Int?, distance = tolerance * duration
        for index in [lower - 1, lower] where rows.indices.contains(index) {
            let row = rows[index]
            let gap = max(0, Double(row.first) - target, target - Double(row.last))
            if gap <= distance { best = index; distance = gap }
        }
        return best
    }

    func selection(from a: CGFloat, to b: CGFloat, tolerance: CGFloat) -> ClosedRange<Int>? {
        let left = min(a, b), right = max(a, b)
        let rows = report.rows
        guard var first = nearest(left, tolerance: 1), var last = nearest(right, tolerance: 1) else { return nil }
        if x(rows[first].end) < left - tolerance { first += 1 }
        if x(rows[last].start) > right + tolerance { last -= 1 }
        guard first <= last, rows.indices.contains(first), rows.indices.contains(last),
              x(rows[first].start) <= right + tolerance, x(rows[last].end) >= left - tolerance else { return nil }
        return first...last
    }
}

struct CapacityChart: View {
    let plot: CapacityPlot
    let metric: CapacityMetric
    @Binding var span: ClosedRange<Int>?
    var focused: FocusState<Bool>.Binding
    var preview: ClosedRange<Int>?
    @Environment(\.instrumentReduceMotion) private var reduced
    @Environment(\.isEnabled) private var enabled
    @State private var hover: CGFloat?
    @State private var anchor: Int?
    @State private var cursor: Int?
    private var rows: [CapacityBucket] { plot.report.rows }
    static let height: CGFloat = 206
    private let axisWidth: CGFloat = 84
    private let inset: CGFloat = 6

    private struct Layer: Hashable {
        let metric: CapacityMetric
        let range: CapacityRange
        let pool: String?
    }

    var body: some View {
        let layer = Layer(metric: metric, range: plot.report.range, pool: plot.report.selected?.id)
        if let scale = plot.scales[metric] {
            // Keep the axes legible and preserve the pointer surface and keyboard
            // focus across refreshes and resizes.
            ZStack(alignment: .topLeading) {
                graph(scale, layer: layer)
                GeometryReader { proxy in
                    let size = proxy.size
                    let tolerance = max(7 / max(1, size.width), 180 / plot.duration)
                    if let shown = span ?? preview, rows.indices.contains(shown.upperBound) {
                        selection(shown, scale: scale, size: size)
                            .opacity(span == nil ? 0.76 : 1)
                            .transition(.opacity)
                    }
                    if let hover, let index = plot.nearest(hover, tolerance: tolerance), enabled {
                        tip(rows[index], scale: scale, size: size).allowsHitTesting(false)
                    }
                    ReviewPointer(hover: { hover = $0 }, select: { a, b in
                        guard enabled, let selection = plot.selection(from: a, to: b, tolerance: tolerance) else { return }
                        focused.wrappedValue = true
                        anchor = a <= b ? selection.lowerBound : selection.upperBound
                        cursor = a <= b ? selection.upperBound : selection.lowerBound
                        span = selection
                    })
                }
                .padding(.vertical, inset).padding(.trailing, axisWidth + 8).padding(.bottom, 22)
            }
            .frame(height: Self.height).font(.system(size: 10, weight: .medium)).monospacedDigit()
            .foregroundStyle(InstrumentInk.secondary)
            .inspectionFocus(focused)
            .overlay(alignment: .bottomTrailing) {
                if focused.wrappedValue && span == nil && hover == nil { ChartKeyboardHint() }
            }
            .accessibilityElement(children: .ignore).accessibilityLabel(metric.title)
            .accessibilityValue(description)
            .accessibilityHint(L10n.text("用左右键查看相邻时段，按住 Shift 扩展选区，按 Esc 返回。"))
            .accessibilityAdjustableAction { step($0 == .increment ? 1 : -1, extend: false) }
            .onKeyPress(keys: [.leftArrow, .rightArrow, .escape]) { key in
                guard enabled else { return .ignored }
                if key.key == .escape { span = nil }
                else { step(key.key == .leftArrow ? -1 : 1, extend: key.modifiers.contains(.shift)) }
                return .handled
            }
            .onChange(of: span) { _, value in
                if value == nil { anchor = nil; cursor = nil }
            }
            .onChange(of: layer) { _, _ in hover = nil }
        }
    }

    private func graph(_ scale: CapacityPlot.Scale, layer: Layer) -> some View {
        VStack(spacing: 7) {
            HStack(spacing: 8) {
                ZStack {
                    // Remove the old series immediately. Two curves under the new
                    // axis, even briefly, would look like a comparison.
                    CapacityCurve(scale: scale).id(layer)
                        .transition(.asymmetric(insertion: .opacity, removal: .identity))
                }.padding(.vertical, inset)
                    .animation(reduced ? nil : InstrumentDesign.Motion.feedback, value: layer)
                VStack(alignment: .trailing, spacing: 0) {
                    ForEach(0...scale.intervals, id: \.self) { i in
                        if i != 0 { Spacer(minLength: 0) }
                        let value = scale.low + scale.extent * Double(scale.intervals - i) / Double(scale.intervals)
                        Text(metric == .utilization ? L10n.percent(value, fractionDigits: scale.digits)
                             : L10n.format("%@ GB", L10n.decimal(value / 1e9, fractionDigits: scale.digits)))
                            .lineLimit(1).minimumScaleFactor(0.72)
                    }
                }.frame(width: axisWidth, alignment: .trailing)
            }
            GeometryReader { proxy in
                let count = proxy.size.width < 520 ? 2 : 4
                let spacing = proxy.size.width / CGFloat(count)
                ForEach(0...count, id: \.self) { i in
                    let time = plot.start.addingTimeInterval(plot.duration * Double(i) / Double(count))
                    let day = plot.report.range == .day
                    let edge = i == 0 || i == count
                    let width = spacing * (edge ? 0.64 : 0.66)
                    Text(L10n.date(time, date: day && (!edge || width < 110) ? .omitted : .numeric,
                                   time: day ? .shortened : .omitted))
                        .lineLimit(1).minimumScaleFactor(0.7)
                        .frame(width: width, alignment: i == 0 ? .leading : i == count ? .trailing : .center)
                        .offset(x: spacing * CGFloat(i) - (i == 0 ? 0 : i == count ? width : width / 2))
                }
            }.frame(height: 15).padding(.trailing, axisWidth + 8)
        }.lineLimit(1).minimumScaleFactor(0.72)
    }

    private func marker(_ x: CGFloat, y: CGFloat) -> some View {
        Circle().fill(InstrumentInk.accent).overlay(Circle().strokeBorder(InstrumentInk.surface, lineWidth: 1.5))
            .frame(width: 9, height: 9).position(x: x, y: y)
    }

    private func selection(_ span: ClosedRange<Int>, scale: CapacityPlot.Scale, size: CGSize) -> some View {
        let first = rows[span.lowerBound], last = rows[span.upperBound]
        let a = plot.x(first.start) * size.width, b = plot.x(last.end) * size.width
        let start = metric.value(total: first.total, available: first.firstFree)
        let end = metric.value(total: last.total, available: last.lastFree)
        return ZStack(alignment: .topLeading) {
            if b - a > 1 {
                Rectangle().fill(InstrumentInk.accent.opacity(0.12)).frame(width: b - a).offset(x: a)
                Rectangle().fill(InstrumentInk.accent.opacity(0.8)).frame(width: 1).offset(x: a)
                marker(a, y: (1 - (start - scale.low) / scale.extent) * size.height)
            }
            Rectangle().fill(InstrumentInk.accent.opacity(0.8)).frame(width: 1).offset(x: b)
            marker(b, y: (1 - (end - scale.low) / scale.extent) * size.height)
        }.allowsHitTesting(false)
    }

    private func step(_ delta: Int, extend: Bool) {
        guard !rows.isEmpty else { return }
        hover = nil
        let old = span?.upperBound ?? (delta > 0 ? -1 : rows.count)
        let matched = if let cursor, let anchor { span == min(anchor, cursor)...max(anchor, cursor) } else { false }
        let value = min(rows.count - 1, max(0, (matched ? cursor ?? old : old) + delta))
        let origin = extend && span != nil ? (matched ? anchor ?? old : span?.lowerBound ?? old) : value
        anchor = origin
        cursor = value
        span = min(value, origin)...max(value, origin)
    }

    private var description: String {
        guard let row = span.map({ rows[$0.upperBound] }) ?? rows.last else { return "" }
        let change = span.flatMap { plot.report.growth(in: $0) }.map { L10n.text("净增长") + " " + signedSpace($0) }
        return [capacityTime(span.map { rows[$0.lowerBound].start } ?? row.start, row.end), L10n.percent(row.fraction, fractionDigits: 2),
                L10n.format("已用 %@ / %@", ByteRateFormatter.bytes(row.used.magnitude), ByteRateFormatter.bytes(row.total.magnitude)),
                L10n.text("可用空间") + " " + ByteRateFormatter.bytes(row.lastFree.magnitude), change]
            .compactMap { $0 }.joined(separator: ", ")
    }

    private func tip(_ row: CapacityBucket, scale: CapacityPlot.Scale, size: CGSize) -> some View {
        let x = plot.x(row.end) * size.width
        let y = (1 - (metric.value(total: row.total, available: row.lastFree) - scale.low) / scale.extent) * size.height
        let width = min(292, size.width)
        let center = max(width / 2, min(size.width - width / 2, x))
        let height: CGFloat = row.samples > 1 ? 72 : 54
        return ZStack(alignment: .topLeading) {
            Rectangle().fill(InstrumentInk.secondary.opacity(0.55)).frame(width: 1).offset(x: x)
            marker(x, y: y)
            VStack(alignment: .leading, spacing: 4) {
                Text(capacityTime(row.start, row.end)).foregroundStyle(InstrumentInk.secondary)
                HStack(spacing: 8) {
                    tipValue(.utilization, L10n.percent(row.fraction, fractionDigits: 2))
                    tipValue(.used, L10n.text("已用") + " " + ByteRateFormatter.bytes(row.used.magnitude))
                    tipValue(.free, L10n.text("可用空间") + " " + ByteRateFormatter.bytes(row.lastFree.magnitude))
                }
                if row.samples > 1 {
                    Text(L10n.text("最低可用空间") + " " + ByteRateFormatter.bytes(row.minimum.magnitude))
                }
            }.font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.75)
                .foregroundStyle(InstrumentInk.strong).padding(.horizontal, 10)
                .frame(width: width, height: height, alignment: .leading)
                .background(InstrumentInk.surface, in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(InstrumentInk.separator))
                .shadow(color: .black.opacity(0.09), radius: 5, y: 2)
                .position(x: center, y: y < height + 10 ? size.height - height / 2 : height / 2)
        }
    }

    private func tipValue(_ item: CapacityMetric, _ text: String) -> some View {
        Text(text).fontWeight(item == metric ? .semibold : .regular)
            .foregroundStyle(item == metric ? InstrumentInk.accent : InstrumentInk.strong)
    }
}

private struct CapacityCurve: View {
    let scale: CapacityPlot.Scale
    @Environment(\.visualEffectLevel) private var effects

    var body: some View {
        Canvas { context, size in
            let transform = CGAffineTransform(scaleX: size.width, y: size.height)
            for i in 0...scale.intervals {
                let y = size.height * Double(i) / Double(scale.intervals)
                var rule = Path()
                rule.move(to: CGPoint(x: 0, y: y))
                rule.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(rule, with: .color(InstrumentInk.secondary.opacity(0.18)), lineWidth: 0.65)
            }
            if effects.usesChartFills {
                context.fill(scale.fill.applying(transform), with: .linearGradient(
                    Gradient(colors: [InstrumentInk.meter.opacity(0.18), InstrumentInk.meter.opacity(0.015)]),
                    startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            }
            context.stroke(scale.stroke.applying(transform), with: .color(InstrumentInk.accent),
                           style: .init(lineWidth: InstrumentDesign.Stroke.chart, lineCap: .round, lineJoin: .round))
            for point in scale.isolated {
                let p = point.applying(transform)
                context.fill(Path(ellipseIn: CGRect(x: p.x - 2.5, y: p.y - 2.5, width: 5, height: 5)),
                             with: .color(InstrumentInk.accent))
            }
        }.overlay {
            // Keep the last observation visible even at the right edge of the canvas.
            if let point = scale.stroke.currentPoint {
                GeometryReader { proxy in
                    Circle().fill(InstrumentInk.accent)
                        .overlay(Circle().strokeBorder(InstrumentInk.surface, lineWidth: 1.5))
                        .frame(width: 9, height: 9)
                        .position(x: proxy.size.width * point.x, y: proxy.size.height * point.y)
                }
            }
        }.allowsHitTesting(false)
    }
}

func capacityTime(_ start: Date, _ end: Date) -> String {
    let left = L10n.date(start, date: .numeric, time: .shortened)
    guard start != end else { return left }
    return left + " – " + L10n.date(end, date: Calendar.current.isDate(start, inSameDayAs: end) ? .omitted : .numeric, time: .shortened)
}
